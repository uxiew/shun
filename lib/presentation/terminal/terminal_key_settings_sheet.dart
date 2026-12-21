import 'package:flutter/material.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shun/presentation/localization/localized_widgets.dart';

import '../../domain/models/settings.dart';
import '../ui/components.dart';
import '../ui/form_gap.dart';
import 'terminal_keys.dart';

class TerminalKeySettingsResult {
  const TerminalKeySettingsResult({
    required this.order,
    required this.customKeys,
    required this.hostScope,
  });

  final List<String> order;
  final List<TerminalCustomKey> customKeys;

  /// [order] 是这台主机专用的，不是全局的。
  final bool hostScope;
}

/// 快捷键设置：排序、加减、模板、只给这台主机（R45）。点「保存」才生效，关掉就是没改。
///
/// [hostLabel] 为 null 时（没进保险库的临时连接）没有「只给这台主机」：那份布局没地方存。
Future<TerminalKeySettingsResult?> showTerminalKeySettings(
  BuildContext context, {
  required List<String> globalOrder,
  required List<TerminalCustomKey> customKeys,
  String? hostLabel,
  List<String>? hostOrder,
}) =>
    showShunSheet<TerminalKeySettingsResult>(
      context: context,
      expanded: true,
      // 底部面板是抬起后的页面层：里面的卡片、胶囊从这一层再往上数，深色下不然会和面板同色。
      builder: (context) => prism.Theme(
        data: prism.Theme.of(context).elevated,
        child: _TerminalKeySettingsSheet(
          globalOrder: globalOrder,
          customKeys: customKeys,
          hostLabel: hostLabel,
          hostOrder: hostOrder,
        ),
      ),
    );

class _TerminalKeySettingsSheet extends StatefulWidget {
  const _TerminalKeySettingsSheet({
    required this.globalOrder,
    required this.customKeys,
    required this.hostLabel,
    required this.hostOrder,
  });

  final List<String> globalOrder;
  final List<TerminalCustomKey> customKeys;
  final String? hostLabel;
  final List<String>? hostOrder;

  @override
  State<_TerminalKeySettingsSheet> createState() =>
      _TerminalKeySettingsSheetState();
}

class _TerminalKeySettingsSheetState extends State<_TerminalKeySettingsSheet> {
  late final List<String> _working = [
    ...(widget.hostOrder ?? widget.globalOrder),
  ];
  late final List<TerminalCustomKey> _custom = [...widget.customKeys];
  late bool _hostScope = widget.hostOrder != null;

  String _labelFor(String id) {
    final builtIn = terminalQuickKeySpecs[id];
    if (builtIn != null) return builtIn.semanticsLabel ?? builtIn.label;
    for (final key in _custom) {
      if (key.id == id) return key.label;
    }
    return id;
  }

  /// 还能加的键：没在列表里的内置键和自定义键。
  List<String> get _addable => [
        for (final id in supportedTerminalQuickKeys)
          if (!_working.contains(id) && terminalQuickKeySpecs.containsKey(id))
            id,
        for (final key in _custom)
          if (!_working.contains(key.id)) key.id,
      ];

  void _replace(List<String> order) => setState(() {
        _working
          ..clear()
          ..addAll(order);
      });

  Future<void> _pickKeyToAdd(BuildContext context, List<String> addable) async {
    final chosen = await showShunSheet<String>(
      context: context,
      title: '添加按键',
      builder: (sheet) => ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          ShunSection(
            children: [
              for (final id in addable)
                ShunListRow(
                  key: ValueKey('terminal-keys-add-$id'),
                  title: _labelFor(id),
                  onTap: () => Navigator.pop(sheet, id),
                ),
            ],
          ),
        ],
      ),
    );
    if (chosen != null && mounted) {
      setState(() => _working.add(chosen));
    }
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * .78,
      child: Column(
        children: [
          Expanded(
            child: ReorderableListView.builder(
              // 开关、模板、添加按钮放列表头，跟着列表滚：横屏这个框只有 280dp 高，钉在上面的话放不下。
              header: _header(context),
              // 拖起来的那一行自己就是一张卡片，不再垫一块方的底。
              proxyDecorator: (child, _, __) =>
                  Material(type: MaterialType.transparency, child: child),
              itemCount: _working.length,
              onReorderItem: (oldIndex, newIndex) => setState(() {
                final value = _working.removeAt(oldIndex);
                _working.insert(newIndex, value);
              }),
              itemBuilder: (context, index) => _row(_working[index]),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              width: double.infinity,
              child: ShunButton(
                key: const ValueKey('terminal-keys-save'),
                onPressed: () => Navigator.pop(
                  context,
                  TerminalKeySettingsResult(
                    order: _working,
                    customKeys: _custom,
                    hostScope: _hostScope,
                  ),
                ),
                label: '保存快捷键',
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _header(BuildContext context) {
    final hostLabel = widget.hostLabel;
    final addable = _addable;
    final colors = prism.Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 8, 8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      header: true,
                      child: LText(
                        '快捷键设置',
                        style: prism.AppTextStyle.title3
                            .of(context, emphasized: true)
                            .copyWith(color: colors.onSurface),
                      ),
                    ),
                    LText(
                      '拖动排序，放不下自动换行',
                      style: prism.AppTextStyle.footnote
                          .of(context)
                          .copyWith(color: colors.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              ShunButton(
                kind: ShunButtonKind.text,
                onPressed: () => setState(() {
                  _working
                    ..clear()
                    ..addAll(defaultTerminalQuickKeys);
                  // 专用布局只管这台主机，不能顺手把所有主机共用的自定义键清了。
                  if (!_hostScope) _custom.clear();
                }),
                label: '恢复默认',
              ),
            ],
          ),
        ),
        if (hostLabel != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 3, 16, 3),
            // 和设置页的开关同一种行：单独一行也按分组画，四角是圆的、底下没有分隔线。
            child: prism.generateGroup([
              ShunSwitchRow(
                key: const ValueKey('terminal-keys-host-scope'),
                title: '只给这台主机用',
                subtitle: hostLabel,
                subtitleIsData: true,
                value: _hostScope,
                onChanged: (value) {
                  setState(() => _hostScope = value);
                  // 打开：从眼前这一套改起。关掉：回到全局那一套。
                  if (!value) _replace(widget.globalOrder);
                },
              ),
            ]),
          ),
        SizedBox(
          height: 48,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            children: [
              for (final template in terminalKeyTemplates)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Center(
                    child: ShunFilterChip(
                      key: ValueKey('terminal-keys-template-${template.id}'),
                      label: template.label,
                      selected: false,
                      onPressed: () => _replace(template.keys),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ShunButton(
                key: const ValueKey('terminal-keys-add'),
                kind: ShunButtonKind.tonal,
                onPressed: addable.isEmpty
                    ? null
                    : () => _pickKeyToAdd(context, addable),
                icon: Icons.add,
                label: '添加按键',
              ),
              const SizedBox(height: 6),
              ShunButton(
                kind: ShunButtonKind.tonal,
                onPressed: () async {
                  final key = await _editCustomKey(context);
                  if (key == null) return;
                  setState(() {
                    _custom.add(key);
                    _working.add(key.id);
                  });
                },
                icon: Icons.add,
                label: '添加自定义快捷键',
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 高一层的卡片：开关那一行、列表里的每个键各一张，之间留缝，不画分隔线。
  static Widget _card(Color color, Widget child, {Key? key}) => Padding(
        key: key,
        padding: const EdgeInsets.fromLTRB(16, 3, 16, 3),
        child: DecoratedBox(
          decoration: ShapeDecoration(color: color, shape: prism.AppShape.md),
          child: Material(type: MaterialType.transparency, child: child),
        ),
      );

  Widget _row(String id) {
    final customIndex = _custom.indexWhere((key) => key.id == id);
    final colors = prism.Theme.of(context).colorScheme;
    return _card(
      key: ValueKey(id),
      prism.SurfaceContext(context).raisedSurfaceLevel.colorOf(colors),
      _rowTile(id, customIndex),
    );
  }

  Widget _rowTile(String id, int customIndex) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: prism.ListRow(
        minHeight: 40,
        leading: const Icon(Icons.drag_handle),
        title: LText(_labelFor(id)),
        subtitle: customIndex < 0
            ? const LText('内置按键')
            : LText('发送：${_custom[customIndex].value}'),
        trailing: customIndex < 0
            ? IconButton(
                key: ValueKey('terminal-key-remove-$id'),
                tooltip: localized('拿掉'),
                // 一个键都没有的话，读回来会当成没设置、变回默认，少一路会意外。
                onPressed: _working.length <= 1
                    ? null
                    : () => setState(() => _working.remove(id)),
                icon: const Icon(Icons.remove_circle_outline),
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: localized('编辑'),
                    onPressed: () async {
                      final key = await _editCustomKey(
                        context,
                        initial: _custom[customIndex],
                      );
                      if (key == null) return;
                      setState(() => _custom[customIndex] = key);
                    },
                    icon: const Icon(Icons.edit_outlined),
                  ),
                  IconButton(
                    tooltip: localized('删除'),
                    onPressed: _working.length <= 1
                        ? null
                        : () => setState(() {
                              _custom.removeAt(customIndex);
                              _working.remove(id);
                            }),
                    icon: const Icon(Icons.delete_outline),
                  ),
                ],
              ),
      ),
    );
  }

  Future<TerminalCustomKey?> _editCustomKey(
    BuildContext context, {
    TerminalCustomKey? initial,
  }) async {
    final label = TextEditingController(text: initial?.label);
    final value = TextEditingController(text: initial?.value);
    return showShunDialog<TerminalCustomKey>(
      context: context,
      builder: (context) => ShunAlertDialog(
        hasFields: true,
        title: initial == null ? '添加自定义快捷键' : '编辑自定义快捷键',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ShunTextField(
              controller: label,
              autofocus: true,
              label: '显示名称',
              hintText: '例如：清屏',
            ),
            const FormGap(),
            ShunTextField(
              controller: value,
              label: '发送内容',
              hintText: r'例如：clear\n 或 \x03',
              helperText: r'支持 \n、\t、\e 和 \xNN 转义',
            ),
          ],
        ),
        actions: [
          ShunButton(
            kind: ShunButtonKind.text,
            onPressed: () => Navigator.pop(context),
            label: '取消',
          ),
          ShunButton(
            onPressed: () {
              final keyLabel = label.text.trim();
              final keyValue = value.text;
              if (keyLabel.isEmpty || keyValue.isEmpty) return;
              Navigator.pop(
                context,
                TerminalCustomKey(
                  id: initial?.id ??
                      'custom-${DateTime.now().microsecondsSinceEpoch}',
                  label: keyLabel,
                  value: keyValue,
                ),
              );
            },
            label: '确定',
          ),
        ],
      ),
    );
  }
}
