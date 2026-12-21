import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../../application/terminal/terminal_compose.dart';
import '../../domain/models/settings.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../localization/localized_widgets.dart';
import 'terminal_compose_box.dart';
import 'terminal_key_button.dart';
import 'terminal_keys.dart';

/// 终端下面的输入面板（R25 第一部分，所有者 10-07 提的；参考 LobiShell、UU 远程这类移动端的交互，没用它们的素材）：
/// 一页是 App 自己的按键面板，一页是大输入框，左右滑动切换、往哪边滑都不到头（R26），
/// 顶上的两个标签也能点着切（读屏软件用）。往下滑收起面板和输入法，往上滑换回系统键盘。
///
/// 面板开着时系统键盘收着（大输入框那页点进框里才弹），它占的就是系统键盘原来的位置。
/// 面板落在页面那一层的底色上，键帽、分页胶囊比它高一层；选中的那一页、那个分页用主色（R94）。
/// 按键面板的键和快捷键栏走同一个出口（[TerminalKeyActions]：功能键交给引擎编码，文字经修饰键发），
/// 大输入框按 R19 的粘贴发（[TerminalComposeBox]）。
class TerminalInputPanel extends StatefulWidget {
  const TerminalInputPanel({
    super.key,
    required this.session,
    required this.mode,
    required this.onModeChanged,
    required this.keyActions,
    required this.customKeys,
    required this.drafts,
    required this.composeFocus,
    required this.onSystemKeyboard,
    required this.onHide,
    this.onCompose,
    this.secureKeyboard = false,
    this.dense = false,
    this.showHeader = true,
    this.transparentBackground = false,
  });

  /// 输入发往的那一格的当前连接。
  final ActiveTerminalSession session;

  /// [terminalInputKeys] 或 [terminalInputCompose]。
  final String mode;
  final ValueChanged<String> onModeChanged;
  final TerminalKeyActions keyActions;

  /// 用户在快捷键栏里加的自定义快捷键，面板里另有一页放它们。
  final List<TerminalCustomKey> customKeys;
  final TerminalComposeDrafts drafts;
  final FocusNode composeFocus;

  /// 往上滑：换回系统键盘直接打进终端（原来的方式）。以前顶上那行右边有个按钮，和快捷键栏上的切换按钮
  /// 重复，R26 所有者要求去掉，那个位置换成「粘贴」。
  final VoidCallback onSystemKeyboard;

  /// 往下滑：面板和输入法一起收起来（和「收起键盘」、返回键一样）。
  final VoidCallback onHide;

  /// 长按「粘贴」：打开空白的多行编辑框（R19）。点一下粘贴走 [keyActions] 的 onPaste。
  final VoidCallback? onCompose;
  final bool secureKeyboard;

  /// 地方很小（横屏弹着键盘）：大输入框只留一行。
  final bool dense;

  /// 顶上那一行（两个标签、分页、粘贴）。在大输入框里打字、系统键盘弹着时收起来，地方留给框；
  /// 那时要换页可以左右滑，换回系统键盘用快捷键栏上的按钮。
  final bool showHeader;
  final bool transparentBackground;

  @override
  State<TerminalInputPanel> createState() => _TerminalInputPanelState();
}

/// 按键面板里的几页。
enum _KeyPage { common, symbols, control, function, custom }

class _TerminalInputPanelState extends State<TerminalInputPanel> {
  /// 两页轮着排、页号的奇偶定是哪一页，从中间起步：往哪边滑都是另一页（R26）。
  /// 以前只有两页，在按键面板上往右滑、在大输入框上往左滑都滑不动。
  static const _loopStart = 10000;
  late final _pages =
      PageController(initialPage: _loopStart + _parity(widget.mode));
  var _keyPage = _KeyPage.common;

  /// 这一次上下拖了多远，判断是不是「上滑」「下滑」。
  var _verticalDrag = 0.0;

  /// 大输入框那页上这一根手指：从哪里按下、按下时翻到哪了，见 [_composeSwipe]。
  ({int pointer, Offset start, double? page})? _composeTouch;

  static int _parity(String mode) => mode == terminalInputCompose ? 1 : 0;

  static String _modeAt(int page) =>
      page.isOdd ? terminalInputCompose : terminalInputKeys;

  @override
  void didUpdateWidget(covariant TerminalInputPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_pages.hasClients) {
      final current = _pages.page?.round() ?? _pages.initialPage;
      if (_modeAt(current) != widget.mode) _pages.jumpToPage(current + 1);
    }
    if (_keyPage == _KeyPage.custom && widget.customKeys.isEmpty) {
      _keyPage = _KeyPage.common;
    }
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  void _show(String mode) {
    if (mode == widget.mode) return;
    widget.onModeChanged(mode);
  }

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    final composing = widget.mode == terminalInputCompose;
    return GestureDetector(
      // 上下滑（R26）：和左右换页不打架；从键上起步也算，键不会被按下（移动超过触摸容差就不算点击）。
      // 键多到要上下滚的时候（很矮的面板），键区里的上下滑归滚动，在顶上那行滑照样算。
      onVerticalDragStart: (_) => _verticalDrag = 0,
      onVerticalDragUpdate: (details) => _verticalDrag += details.delta.dy,
      onVerticalDragEnd: _onVerticalDragEnd,
      child: Material(
        key: const ValueKey('terminal-input-panel'),
        color: widget.transparentBackground
            ? Colors.transparent
            : prism.SurfaceLevel.page.colorOf(colors),
        child: Column(
          children: [
            if (widget.showHeader && !widget.dense) _header(context, composing),
            Expanded(
              child: PageView.builder(
                key: const ValueKey('terminal-input-panel-pages'),
                controller: _pages,
                onPageChanged: (index) => _show(_modeAt(index)),
                itemBuilder: (context, index) => index.isOdd
                    ? _composeSwipe(
                        TerminalComposeBox(
                          session: widget.session,
                          drafts: widget.drafts,
                          focusNode: widget.composeFocus,
                          secureKeyboard: widget.secureKeyboard,
                          dense: widget.dense,
                        ),
                      )
                    : AnimatedBuilder(
                        animation: widget.keyActions.input,
                        builder: (context, _) => _keysPage(),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 大输入框占了整页，Android 上在框里横着拖会被框自己的选字手势认领走（一拖就认领，单指拖又什么都不选），
  /// PageView 收不到，这一页就滑不走。这里直接看手指：横着划过 64dp、横的是竖的两倍以上，就翻一页。
  /// 从按钮那一行起步时 PageView 自己在翻（松手时页已经不在原处），这里不再翻一次。
  Widget _composeSwipe(Widget child) => Listener(
        onPointerDown: (event) => _composeTouch ??= (
          pointer: event.pointer,
          start: event.position,
          page: _pages.page,
        ),
        onPointerUp: (event) {
          final touch = _composeTouch;
          if (touch == null || touch.pointer != event.pointer) return;
          _composeTouch = null;
          final delta = event.position - touch.start;
          if (delta.dx.abs() < 64 || delta.dx.abs() < delta.dy.abs() * 2) {
            return;
          }
          final page = _pages.page;
          if (page == null || page != touch.page) return;
          unawaited(_pages.animateToPage(
            page.round() + (delta.dx < 0 ? 1 : -1),
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeOut,
          ));
        },
        onPointerCancel: (event) {
          if (_composeTouch?.pointer == event.pointer) _composeTouch = null;
        },
        child: child,
      );

  /// 拖过 48dp 或者甩得够快才算，手指抖一下不算。
  void _onVerticalDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    final distance = _verticalDrag;
    _verticalDrag = 0;
    if (distance > 48 || velocity > 600) {
      widget.onHide();
    } else if (distance < -48 || velocity < -600) {
      widget.onSystemKeyboard();
    }
  }

  Widget _header(BuildContext context, bool composing) {
    // 单独一行取译文：本地化覆盖检查按引号抓中文，插值里套引号会被抓成半截。
    final sendTo = localized('发到');
    final pages = [
      (_KeyPage.common, '常用'),
      (_KeyPage.symbols, '符号'),
      (_KeyPage.control, '组合键'),
      (_KeyPage.function, 'F 键'),
      if (widget.customKeys.isNotEmpty) (_KeyPage.custom, '自定义'),
    ];
    final colors = prism.Theme.of(context).colorScheme;
    final raised =
        prism.SurfaceContext(context).raisedSurfaceLevel.colorOf(colors);
    return SizedBox(
      height: 48,
      child: Row(
        children: [
          _modeTab(
            key: const ValueKey('terminal-input-tab-keys'),
            icon: Icons.keyboard_alt_outlined,
            label: '按键面板',
            selected: !composing,
            onPressed: () => _show(terminalInputKeys),
          ),
          _modeTab(
            key: const ValueKey('terminal-input-tab-compose'),
            icon: Icons.edit_note,
            label: '大输入框',
            selected: composing,
            onPressed: () => _show(terminalInputCompose),
          ),
          Expanded(
            child: composing
                ? Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Text(
                      '$sendTo ${widget.session.host.label}',
                      key: const ValueKey('terminal-compose-target'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: prism.AppTextStyle.subheadline
                          .of(context, emphasized: true)
                          .copyWith(color: colors.onSurfaceVariant),
                    ),
                  )
                : ListView(
                    key: const ValueKey('terminal-key-pages'),
                    scrollDirection: Axis.horizontal,
                    children: [
                      for (final (page, label) in pages)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 2),
                          child: _KeyPagePill(
                            key: ValueKey('terminal-key-page-${page.name}'),
                            label: label,
                            selected: _keyPage == page,
                            raisedColor: raised,
                            onPressed: () => setState(() => _keyPage = page),
                          ),
                        ),
                    ],
                  ),
          ),
          // 快捷栏和面板不重复放粘贴键：点一下粘贴（先预览，R19），长按打开多行编辑。
          // 大输入框那页不放：粘贴进框里用输入法自己的，这里的会绕过框直接进终端。
          if (!composing)
            SizedBox.square(
              key: const ValueKey('terminal-input-paste'),
              dimension: 48,
              child: TerminalKeyButton(
                spec: pasteKey,
                selected: false,
                onPressed: widget.keyActions.press,
                onLongPress: widget.onCompose,
                onLongPressHint: widget.onCompose == null ? null : '多行编辑',
              ),
            ),
        ],
      ),
    );
  }

  Widget _modeTab({
    required Key key,
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onPressed,
  }) =>
      IconButton(
        key: key,
        tooltip: localized(label),
        isSelected: selected,
        onPressed: onPressed,
        style: _modeTabStyle(context, selected),
        icon: Icon(icon),
      );

  /// 两个标签是页头那种 40dp 的圆钮（点按范围仍是 48dp）：当前这一页用主色，另一页是高一层的底色。
  static ButtonStyle _modeTabStyle(BuildContext context, bool selected) {
    final colors = prism.Theme.of(context).colorScheme;
    return IconButton.styleFrom(
      backgroundColor: selected
          ? colors.primary
          : prism.SurfaceContext(context).raisedSurfaceLevel.colorOf(colors),
      foregroundColor: selected ? colors.onPrimary : colors.onSurface,
      iconSize: 22,
      fixedSize: const Size.square(40),
      minimumSize: const Size.square(40),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.padded,
      shape: const CircleBorder(),
    );
  }

  Widget _keysPage() => LayoutBuilder(
        builder: (context, constraints) => _keyGrid(constraints.maxWidth),
      );

  Widget _keyGrid(double width) {
    // 横屏（一行放得下 12 个 52dp 的键）：每页摆成两行，面板矮，终端多留几行；竖屏摆成四行。
    final wide = width - 8 >= 12 * 52;
    final maxWidth = wide ? 12 * 72.0 : 560.0;
    final inner = math.min(width - 8, maxWidth);
    final rows = switch (_keyPage) {
      _KeyPage.common => wide ? _commonRowsWide : _commonRows,
      // 符号多：每行能放几个就放几个（每个至少 48dp），411dp 宽的手机一行 8 个、四行放完；横屏一行 16 个。
      _KeyPage.symbols =>
        _flow(_symbols, (inner / 48).floor().clamp(6, wide ? 16 : 8)),
      _KeyPage.control => wide ? _pairUp(_controlRows) : _controlRows,
      _KeyPage.function => wide ? _pairUp(_functionRows) : _functionRows,
      _KeyPage.custom => _flow([
          for (final key in widget.customKeys)
            TerminalKeySpec(key.label, text: key.value, decodeEscapes: true),
        ], wide ? 6 : 3),
    };
    final columns = rows.fold(1, (most, row) => math.max(most, row.length));
    // 键和键之间留最多 4dp，但先保证每个键 48dp 宽（UX02）。
    final gap = ((inner / columns - 48) / 2).clamp(0.0, 2.0);
    return SingleChildScrollView(
      key: ValueKey('terminal-key-grid-${_keyPage.name}'),
      padding: const EdgeInsets.fromLTRB(4, 1, 4, 4),
      child: Center(
        child: ConstrainedBox(
          // 横屏很宽：键不用拉成一百多 dp 宽，按竖屏的手感放在中间。
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: Column(
            children: [
              for (final row in rows) _keyRow(row, columns, gap),
            ],
          ),
        ),
      ),
    );
  }

  /// 横屏把四行两两并成两行（第一行接第二行、第三行接第四行）。
  static List<List<TerminalKeySpec?>> _pairUp(
    List<List<TerminalKeySpec?>> rows,
  ) =>
      [
        for (var i = 0; i < rows.length; i += 2)
          [...rows[i], if (i + 1 < rows.length) ...rows[i + 1]],
      ];

  static List<List<TerminalKeySpec?>> _flow(
    List<TerminalKeySpec> keys,
    int columns,
  ) =>
      [
        for (var i = 0; i < keys.length; i += columns)
          keys.sublist(i, math.min(i + columns, keys.length)),
      ];

  Widget _keyRow(List<TerminalKeySpec?> row, int columns, double gap) {
    final actions = widget.keyActions;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: SizedBox(
        // 48dp：Android 的最小触控目标（UX02）。
        height: 48,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 不满一行的（最后一行符号、自定义键）也按整行的格子宽，左对齐。
            for (var i = 0; i < columns; i++)
              Expanded(
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: gap),
                  child: i >= row.length || row[i] == null
                      ? const SizedBox.shrink()
                      : TerminalKeyButton(
                          spec: row[i]!,
                          selected: actions.isSelected(row[i]!),
                          onPressed: actions.press,
                        ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 常用：修饰键、Esc/Tab、退格回车，方向键排成倒 T（↑ 在 ↓ 正上方），翻页和最常用的几个符号。
final _commonRows = <List<TerminalKeySpec?>>[
  [escapeKey, tabKey, ctrlKey, altKey, shiftKey, backspaceKey],
  [ctrlCKey, ctrlDKey, ctrlZKey, arrowUpKey, ctrlLKey, enterKey],
  [homeKey, endKey, arrowLeftKey, arrowDownKey, arrowRightKey, deleteKey],
  [
    pageUpKey,
    pageDownKey,
    symbolKey('/'),
    symbolKey('|'),
    symbolKey('~'),
    symbolKey('-')
  ],
];

/// 常用页横屏的摆法：两行十二个，方向键仍是倒 T（↑ 在 ↓ 正上方）。
final _commonRowsWide = <List<TerminalKeySpec?>>[
  [
    escapeKey,
    tabKey,
    ctrlKey,
    altKey,
    shiftKey,
    backspaceKey,
    pageUpKey,
    homeKey,
    ctrlCKey,
    arrowUpKey,
    ctrlLKey,
    enterKey
  ],
  [
    symbolKey('/'),
    symbolKey('|'),
    symbolKey('~'),
    symbolKey('-'),
    ctrlDKey,
    ctrlZKey,
    pageDownKey,
    endKey,
    arrowLeftKey,
    arrowDownKey,
    arrowRightKey,
    deleteKey
  ],
];

/// 符号：shell 里常用、手机键盘要切两三层才找得到的。按这个顺序一行行排（一行几个看屏幕宽度）。
final _symbols = [
  for (final symbol in const [
    '/', '\\', '|', '~', '`', '-', '_', '=', //
    '+', '*', '&', '^', r'$', '#', '@', '%', //
    '!', '?', "'", '"', ':', ';', ',', '.', //
    '(', ')', '[', ']', '{', '}', '<', '>', //
  ])
    symbolKey(symbol),
];

/// Ctrl 组合：readline（bash、zsh 的 emacs 键位）和 tmux 常用的，面板上没有字母键，单独放一页。
final _controlRows = <List<TerminalKeySpec?>>[
  [for (final letter in 'AEUKWY'.split('')) ctrlLetterKey(letter)],
  [for (final letter in 'RPNBFL'.split('')) ctrlLetterKey(letter)],
  [
    ctrlCKey,
    ctrlDKey,
    ctrlZKey,
    const TerminalKeySpec('Ctrl+\\', text: '\x1c'),
    ctrlLetterKey('O'),
    ctrlLetterKey('X'),
  ],
  [ctrlKey, altKey, shiftKey, escapeKey, tabKey, enterKey],
];

/// F 键：F1–F12，加上 Insert/Delete、Home/End、翻页和修饰键（Shift+F5 这种要先按修饰键）。
final _functionRows = <List<TerminalKeySpec?>>[
  functionKeys.sublist(0, 6),
  functionKeys.sublist(6),
  [insertKey, deleteKey, homeKey, endKey, pageUpKey, pageDownKey],
  [ctrlKey, altKey, shiftKey, escapeKey, tabKey, enterKey],
];

/// 按键面板顶上的分页胶囊：没有描边，选中的用主色，其余和键帽同一层；点按范围不小于 48dp。
class _KeyPagePill extends StatelessWidget {
  const _KeyPagePill({
    super.key,
    required this.label,
    required this.selected,
    required this.raisedColor,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final Color raisedColor;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          child: Center(
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: selected ? colors.primary : raisedColor,
                shape: prism.AppShape.full,
              ),
              // 四个分页在 411dp 宽的手机上要一眼都看得见，不要藏到横向滚动里去：字两边少留点白。
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                child: LText(
                  label,
                  style: prism.AppTextStyle.subheadline
                      .of(context, emphasized: true)
                      .copyWith(
                        color: selected ? colors.onPrimary : colors.onSurface,
                      ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
