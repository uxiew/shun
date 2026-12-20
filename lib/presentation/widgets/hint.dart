import 'package:flutter/material.dart';

import 'package:prism_ui/prism_ui.dart' as prism;
import '../ui/components.dart';
import '../localization/localized_widgets.dart';

// 功能提示：页面上只留控件名和状态，解释收进标题旁的 ⓘ，点开才看。
// 什么该常驻、什么该收进来，见 docs/dev/ui-text.md。

/// 读屏念这个按钮时用的名字。拆成常量是因为本地化覆盖测试按整句查译文，
/// 带插值的中文句子查不到。
const _hintSuffix = '说明';

String hintLabel(String title) {
  final name = localized(title);
  return ShunLocalizations.isEnglish
      ? 'About “$name”'
      : '「$name」${localized(_hintSuffix)}';
}

Future<void> showHint(BuildContext context,
        {required String title, required String message}) =>
    showShunDialog<void>(
      context: context,
      builder: (dialog) => ShunAlertDialog(
        title: title,
        content: LText(message),
        actions: [
          ShunButton(
              kind: ShunButtonKind.text,
              label: '知道了',
              onPressed: () => Navigator.pop(dialog))
        ],
      ),
    );

/// 独立的说明按钮不能与外层行合并语义。
class HintButton extends StatelessWidget {
  const HintButton({super.key, required this.title, required this.message});
  final String title;
  final String message;
  @override
  Widget build(BuildContext context) => prism.IconButton(
        tooltip: hintLabel(title),
        style: const prism.ButtonStyle(
          minimumSize: Size.square(48),
          tapTargetSize: prism.TapTargetSize.padded,
        ),
        iconSize: 18,
        onPressed: () => showHint(context, title: title, message: message),
        icon: const Icon(Icons.info_outline),
      );
}

class HintTitle extends StatelessWidget {
  const HintTitle(this.title, {super.key, this.hint, this.style});

  final String title;
  final String? hint;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          Flexible(child: LText(title, style: style)),
          if (hint != null) HintButton(title: title, message: hint!),
        ],
      );
}
