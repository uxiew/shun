import 'package:flutter/widgets.dart';
import 'package:prism_ui/icons/icons.dart' as glyphs;
import 'package:flutter/services.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../localization/localized_widgets.dart';
import '../widgets/secret_content.dart';
import 'components.dart' show ShunSectionItem;

class _FieldFrame extends StatelessWidget {
  const _FieldFrame({this.label, required this.child});
  final String? label;
  final Widget child;

  @override
  Widget build(BuildContext context) => prism.FilledInputTheme(
        borderRadius: prism.AppRadius.md,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (label != null)
                Padding(
                  padding: const EdgeInsets.only(left: 4, bottom: 6),
                  child: ExcludeSemantics(
                      child: LText(label!,
                          style: prism.AppTextStyle.subheadline
                              .of(context, emphasized: true))),
                ),
              if (label == null)
                child
              else
                Semantics(label: localizedOf(context, label!), child: child),
            ]),
      );
}

// FilledInputTheme 默认只给获得焦点的错误框描边；移开焦点也要能看出是哪项没通过。
prism.InputDecoration _inputDecoration(BuildContext context,
    {String? hintText,
    String? helperText,
    String? errorText,
    Widget? prefixIcon,
    Widget? suffixIcon}) {
  final errorBorder = prism.AppShape.input.copyWith(
      borderRadius: prism.AppRadius.md,
      borderSide: BorderSide(
          color: prism.Theme.of(context).colorScheme.error, width: 2));
  return prism.InputDecoration(
    hintText: hintText == null ? null : localizedOf(context, hintText),
    helperText: helperText == null ? null : localizedOf(context, helperText),
    errorText: errorText == null ? null : localizedOf(context, errorText),
    errorMaxLines: 3,
    errorBorder: errorBorder,
    focusedErrorBorder: errorBorder,
    prefixIcon: prefixIcon,
    suffixIcon: suffixIcon,
  );
}

class ShunTextField extends StatelessWidget {
  const ShunTextField(
      {super.key,
      this.controller,
      this.focusNode,
      this.label,
      this.hintText,
      this.helperText,
      this.errorText,
      this.prefixIcon,
      this.suffixIcon,
      this.autocorrect = false,
      this.enableSuggestions = false,
      this.smartDashesType,
      this.smartQuotesType,
      this.keyboardType,
      this.textInputAction,
      this.onChanged,
      this.onSubmitted,
      this.enabled = true,
      this.autofocus = false,
      this.minLines,
      this.maxLines = 1,
      this.style});
  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? label, hintText, helperText, errorText;
  final Widget? prefixIcon, suffixIcon;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onChanged, onSubmitted;
  final bool enabled, autofocus, autocorrect, enableSuggestions;
  final SmartDashesType? smartDashesType;
  final SmartQuotesType? smartQuotesType;
  final int? minLines, maxLines;
  final TextStyle? style;
  @override
  Widget build(BuildContext context) => _FieldFrame(
        label: label,
        child: prism.TextField(
          enableIMEPersonalizedLearning: false,
          autocorrect: autocorrect,
          enableSuggestions: enableSuggestions,
          smartDashesType: smartDashesType,
          smartQuotesType: smartQuotesType,
          controller: controller,
          focusNode: focusNode,
          onSubmitted: onSubmitted,
          onChanged: onChanged,
          keyboardType: keyboardType,
          textInputAction: textInputAction,
          enabled: enabled,
          autofocus: autofocus,
          minLines: minLines,
          maxLines: maxLines,
          style: style,
          decoration: _inputDecoration(context,
              hintText: hintText,
              helperText: helperText,
              errorText: errorText,
              prefixIcon: prefixIcon,
              suffixIcon: suffixIcon),
        ),
      );
}

/// 密码、口令、token 的输入框：一直关着输入法学习、联想、自动更正（切成明文也关），
/// 显示在屏幕上时窗口防截屏（自带 [SecretContent]，调用处不用再记）。
///
/// [errorText] 非空时标红并念出来；[enabled] 为 false 时框和眼睛按钮都不响应。
class ShunSecretField extends StatefulWidget {
  const ShunSecretField({
    super.key,
    required this.controller,
    required this.label,
    this.hintText,
    this.canReveal = true,
    this.suffixIcon,
    this.helperText,
    this.errorText,
    this.enabled = true,
    this.focusNode,
    this.autofocus = false,
    this.textInputAction,
    this.onSubmitted,
    this.onChanged,
  });

  final TextEditingController controller;

  /// 中文原文，显示时再本地化。
  final String label;
  final String? hintText;
  final bool canReveal;
  final Widget? suffixIcon;

  /// 不超过 16 个汉字（test/ui_rules_test.dart 会查到这里）。
  final String? helperText;
  final String? errorText;
  final bool enabled;
  final FocusNode? focusNode;
  final bool autofocus;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onSubmitted;
  final ValueChanged<String>? onChanged;

  @override
  State<ShunSecretField> createState() => _ShunSecretFieldState();
}

class _ShunSecretFieldState extends State<ShunSecretField> {
  var _obscured = true;

  @override
  Widget build(BuildContext context) => SecretContent(
        child: _FieldFrame(
          label: widget.label,
          child: prism.TextField(
            controller: widget.controller,
            focusNode: widget.focusNode,
            autofocus: widget.autofocus,
            enabled: widget.enabled,
            obscureText: !widget.canReveal || _obscured,
            enableIMEPersonalizedLearning: false,
            enableSuggestions: false,
            autocorrect: false,
            keyboardType: TextInputType.visiblePassword,
            textInputAction: widget.textInputAction,
            onSubmitted: widget.onSubmitted,
            onChanged: widget.onChanged,
            decoration: _inputDecoration(context,
                hintText: widget.hintText,
                helperText: widget.helperText,
                errorText: widget.errorText,
                suffixIcon: !widget.canReveal
                    ? widget.suffixIcon
                    : prism.IconButton(
                        key: ValueKey(widget.enabled),
                        tooltip:
                            localizedOf(context, _obscured ? '显示密码' : '隐藏密码'),
                        onPressed: widget.enabled
                            ? () => setState(() => _obscured = !_obscured)
                            : null,
                        icon: glyphs.GlyphIcon(_obscured
                            ? glyphs.Glyphs.eye
                            : glyphs.Glyphs.eyeOff),
                      )),
          ),
        ),
      );
}

class ShunTextFormField extends StatelessWidget {
  const ShunTextFormField(
      {super.key,
      this.controller,
      this.initialValue,
      this.enabled = true,
      this.autocorrect = false,
      this.enableSuggestions = false,
      this.suffixText,
      this.label,
      this.hintText,
      this.helperText,
      this.errorText,
      this.onChanged,
      this.validator,
      this.autovalidateMode,
      this.minLines,
      this.maxLines = 1,
      this.style,
      this.keyboardType,
      this.textInputAction});
  final TextEditingController? controller;
  final String? initialValue,
      label,
      hintText,
      helperText,
      errorText,
      suffixText;
  final bool enabled, autocorrect, enableSuggestions;
  final ValueChanged<String>? onChanged;
  final FormFieldValidator<String>? validator;
  final AutovalidateMode? autovalidateMode;
  final int? minLines, maxLines;
  final TextStyle? style;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  @override
  Widget build(BuildContext context) => _FieldFrame(
        label: label,
        child: prism.TextFormField(
          controller: controller,
          initialValue: initialValue,
          enabled: enabled,
          enableIMEPersonalizedLearning: false,
          autocorrect: autocorrect,
          enableSuggestions: enableSuggestions,
          onChanged: onChanged,
          keyboardType: keyboardType,
          textInputAction: textInputAction,
          validator: validator,
          autovalidateMode: autovalidateMode,
          minLines: minLines,
          maxLines: maxLines,
          style: style,
          decoration: _inputDecoration(context,
                  hintText: hintText,
                  helperText: helperText,
                  errorText: errorText)
              .copyWith(
                  suffixText: suffixText == null
                      ? null
                      : localizedOf(context, suffixText!)),
        ),
      );
}

class ShunFormRow extends StatelessWidget {
  const ShunFormRow(
      {super.key,
      required this.title,
      this.controller,
      this.hintText,
      this.onChanged,
      this.trailing})
      : assert((controller == null) != (trailing == null));
  final String title;
  final String? hintText;
  final TextEditingController? controller;
  final ValueChanged<String>? onChanged;
  final Widget? trailing;
  @override
  Widget build(BuildContext context) => ShunSectionItem(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(children: [
            Flexible(child: LText(title)),
            const SizedBox(width: 12),
            Expanded(
                flex: 2,
                child: trailing ??
                    prism.TextField(
                      textAlign: TextAlign.end,
                      controller: controller,
                      onChanged: onChanged,
                      decoration: prism.InputDecoration.collapsed(
                        hintText: hintText == null
                            ? null
                            : localizedOf(context, hintText!),
                        border: const prism.NoInputBorder(),
                      ),
                    )),
          ]),
        ),
      );
}
