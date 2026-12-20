import 'package:flutter/material.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../localization/localized_widgets.dart';
import 'components.dart' show ShunBarButton;

/// 只推普通二级页。FadePageRoute 不会为路由下的活动终端创建快照。
Future<T?> pushShunPage<T>(BuildContext context, WidgetBuilder builder) =>
    Navigator.of(context).push<T>(prism.FadePageRoute<T>(builder: builder));

class ShunSubPage extends StatelessWidget {
  const ShunSubPage(
      {super.key,
      required this.title,
      required this.body,
      this.actions = const [],
      this.leading});
  final Widget title, body;
  final List<Widget> actions;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final navigator = Navigator.of(context);
    final colors = prism.Theme.of(context);
    // 外层只提供 SnackBar 和旧控件所需的 Material；键盘高度由 Prism 扣一次。
    return Scaffold(
        resizeToAvoidBottomInset: false,
        body: prism.PrismScaffold(
          bar: PreferredSize(
            preferredSize: const Size.fromHeight(prism.pageToolbarHeight),
            child: prism.FloatingHeader(
              backgroundColor: colors.scaffoldBackgroundColor,
              overhang: 12,
              child: prism.AppBar(
                leading: leading ??
                    (navigator.canPop()
                        ? Center(
                            child: ShunBarButton(
                            key: const ValueKey('shun-page-back'),
                            icon: Icons.arrow_back_ios_new,
                            tooltip: localizedOf(context, '返回'),
                            onPressed: () => navigator.maybePop(),
                          ))
                        : null),
                title: navigator.canPop() || leading != null
                    ? title
                    : Padding(
                        padding: const EdgeInsetsDirectional.only(start: 8),
                        child: title),
                actions: [
                  ...actions,
                  if (actions.isNotEmpty) const SizedBox(width: 8)
                ],
              ),
            ),
          ),
          body: prism.AppBarClearance(child: SafeArea(top: false, child: body)),
        ));
  }
}
