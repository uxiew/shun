import 'package:flutter/material.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../localization/localized_widgets.dart';
import 'components.dart' show ShunBarButton;

/// 仅用于普通二级页。下层终端仍走 PageRouteBuilder，不参与卡片路由之间的截图过渡。
Future<T?> pushShunPage<T>(BuildContext context, WidgetBuilder builder) =>
    Navigator.of(context).push<T>(context.isMobileView
        ? prism.CardPageRoute<T>(builder: builder)
        : prism.FadePageRoute<T>(builder: builder));

class ShunSubPage extends StatelessWidget {
  const ShunSubPage(
      {super.key,
      this.scaffoldKey,
      required this.title,
      required this.body,
      this.actions = const [],
      this.leading});
  final GlobalKey<ScaffoldState>? scaffoldKey;
  final Widget title, body;
  final List<Widget> actions;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final navigator = Navigator.of(context);
    final colors = prism.Theme.of(context);
    // 外层只提供 SnackBar 和旧控件所需的 Material；键盘高度由 Prism 扣一次。
    return Scaffold(
        key: scaffoldKey,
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

class ShunSheetBar extends StatelessWidget implements PreferredSizeWidget {
  const ShunSheetBar(
      {super.key, required this.title, this.leading, this.actions = const []});
  final Widget title;
  final Widget? leading;
  final List<Widget> actions;
  @override
  Size get preferredSize => const Size.fromHeight(56);
  @override
  Widget build(BuildContext context) => prism.AppBar(
        title: title,
        toolbarHeight: preferredSize.height,
        leading: leading == null ? null : Center(child: leading),
        actions: [...actions, const SizedBox(width: 8)],
      );
}
