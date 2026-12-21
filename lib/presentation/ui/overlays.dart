import 'package:flutter/material.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../localization/localized_widgets.dart';
import 'no_intrinsics.dart';

// 始终从调用处入栈；AppLockGate 必须同时盖住页面和弹层。
Future<T?> showShunDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) =>
    prism.showFloatingDialog<T>(
      context: context,
      dismissible: barrierDismissible,
      child: Material(
          type: MaterialType.transparency, child: Builder(builder: builder)),
    );

class _AlertActionScope extends InheritedWidget {
  const _AlertActionScope({required super.child});
  @override
  bool updateShouldNotify(_AlertActionScope oldWidget) => false;
}

class ShunAlertDialog extends StatelessWidget {
  const ShunAlertDialog(
      {super.key,
      required this.title,
      this.content,
      required this.actions,
      this.hasFields = false,
      this.destructive = false});
  final String title;
  final Widget? content;
  final List<Widget> actions;
  final bool hasFields, destructive;
  static bool inActions(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_AlertActionScope>() != null;

  @override
  Widget build(BuildContext context) => prism.AlertDialog(
        title: localizedOf(context, title),
        hasFields: hasFields,
        destructive: destructive,
        actions: [
          for (final action in actions) _AlertActionScope(child: action)
        ],
        child: content == null ? null : NoIntrinsics(child: content!),
      );
}

// 长菜单和整页编辑器首屏需要留出保存与取消动作，不能先缩到半屏再让人找。
const _expandedSheet = prism.SheetProps(detents: [0.94]);

Future<T?> showShunSheet<T>(
        {required BuildContext context,
        required WidgetBuilder builder,
        bool expanded = false,
        String? title}) =>
    prism.showSheet<T>(
        context: context,
        props: expanded ? _expandedSheet : const prism.SheetProps(),
        builder: (_) => _SheetSurface(title: title, builder: builder));

Future<T?> showShunFormSheet<T>(
        {required BuildContext context,
        required WidgetBuilder builder,
        bool expanded = false,
        String? title}) =>
    prism.showFormSheet<T>(
        context: context,
        props: expanded ? _expandedSheet : const prism.SheetProps(),
        builder: (_) => _SheetSurface(title: title, builder: builder));

/// 自带独立高度拖拽手柄的底部浮层（如 ResizableAiPanel）：保持单 Navigator 入栈以受 AppLockGate 保护。
Future<T?> showShunResizableSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
}) =>
    Navigator.of(context).push<T>(
      PageRouteBuilder<T>(
        opaque: false,
        barrierDismissible: true,
        barrierColor: Colors.black54,
        transitionDuration: const Duration(milliseconds: 220),
        reverseTransitionDuration: const Duration(milliseconds: 180),
        pageBuilder: (routeContext, _, __) =>
            SafeArea(top: true, bottom: false, child: builder(routeContext)),
        transitionsBuilder: (_, animation, __, child) => SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0, 1),
            end: Offset.zero,
          ).animate(CurvedAnimation(
            parent: animation,
            curve: Curves.easeOutCubic,
            reverseCurve: Curves.easeInCubic,
          )),
          child: child,
        ),
      ),
    );

/// SnapSheetRoute 和 FormSheetRoute 已经让出键盘高度；这里不再次加 viewInsets。
class _SheetSurface extends StatelessWidget {
  const _SheetSurface({required this.title, required this.builder});
  final String? title;
  final WidgetBuilder builder;
  @override
  Widget build(BuildContext context) {
    final bottom = prism.ScaffoldSurface.of(context).hasDragHandle;
    final color = prism.Theme.of(context).scaffoldBackgroundColor;
    return Material(
      color: color,
      shape: bottom ? prism.AppShape.top(prism.AppCorner.xxl) : null,
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
          top: false,
          bottom: bottom,
          left: bottom,
          right: bottom,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (bottom || title != null)
              prism.FloatingHeader(
                backgroundColor: color,
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  if (bottom) const prism.SheetDragHandle(),
                  if (title != null)
                    Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                        child: Semantics(
                            header: true,
                            child: LText(title!,
                                style:
                                    prism.AppTextStyle.headline.of(context)))),
                ]),
              ),
            Flexible(child: Builder(builder: builder)),
          ])),
    );
  }
}
