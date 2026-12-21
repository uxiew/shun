import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:prism_ui/icons/icons.dart' as glyphs;
import 'package:prism_ui/prism_ui.dart' as prism;

import '../localization/localized_widgets.dart';
import 'components.dart' show ShunSectionItem;
import 'secret_content.dart';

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
    Widget? hint,
    String? helperText,
    String? errorText,
    String? counterText,
    Widget? prefixIcon,
    BoxConstraints? prefixIconConstraints,
    Widget? suffixIcon,
    bool? isDense}) {
  final errorBorder = prism.AppShape.input.copyWith(
      borderRadius: prism.AppRadius.md,
      borderSide: BorderSide(
          color: prism.Theme.of(context).colorScheme.error, width: 2));
  return prism.InputDecoration(
    hint: hint,
    hintText: hintText == null ? null : localizedOf(context, hintText),
    helperText: helperText == null ? null : localizedOf(context, helperText),
    errorText: errorText == null ? null : localizedOf(context, errorText),
    counterText: counterText,
    errorMaxLines: 3,
    errorBorder: errorBorder,
    focusedErrorBorder: errorBorder,
    prefixIcon: prefixIcon,
    prefixIconConstraints: prefixIconConstraints,
    suffixIcon: suffixIcon,
    isDense: isDense,
  );
}

class ShunTextField extends StatelessWidget {
  const ShunTextField(
      {super.key,
      this.controller,
      this.focusNode,
      this.label,
      this.hintText,
      this.hint,
      this.helperText,
      this.errorText,
      this.prefixIcon,
      this.prefixIconConstraints,
      this.suffixIcon,
      this.isDense,
      this.autocorrect = false,
      this.enableSuggestions = false,
      this.smartDashesType,
      this.smartQuotesType,
      this.keyboardType,
      this.textInputAction,
      this.inputFormatters,
      this.maxLength,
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
  final Widget? hint, prefixIcon, suffixIcon;
  final BoxConstraints? prefixIconConstraints;
  final bool? isDense;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final List<TextInputFormatter>? inputFormatters;
  final int? maxLength;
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
          inputFormatters: inputFormatters,
          maxLength: maxLength,
          enabled: enabled,
          autofocus: autofocus,
          minLines: minLines,
          maxLines: maxLines,
          style: style,
          decoration: _inputDecoration(context,
              hint: hint,
              hintText: hintText,
              helperText: helperText,
              errorText: errorText,
              counterText: maxLength == null ? null : '',
              prefixIcon: prefixIcon,
              prefixIconConstraints: prefixIconConstraints,
              suffixIcon: suffixIcon,
              isDense: isDense),
        ),
      );
}

/// 无外框的纯文本/代码编辑区（SFTP 代码编辑器、终端大输入框、屏幕文字快照）：
/// 统一收口到 fields.dart，继承 Prism 的文本选择菜单与放大镜。
class ShunBareTextField extends StatelessWidget {
  const ShunBareTextField({
    super.key,
    this.controller,
    this.focusNode,
    this.undoController,
    this.style,
    this.strutStyle,
    this.maxLines,
    this.minLines,
    this.expands = false,
    this.readOnly = false,
    this.showCursor,
    this.textAlignVertical,
    this.keyboardType,
    this.textInputAction,
    this.autofocus = false,
    this.enabled = true,
    this.allowImeSuggestions = false,
    this.filled = false,
    this.fillColor,
    this.borderRadius,
    this.focusedBorderSide = BorderSide.none,
    this.hintText,
    this.contentPadding = const EdgeInsets.fromLTRB(6, 12, 8, 12),
    this.onChanged,
    this.onSubmitted,
  });

  final TextEditingController? controller;
  final FocusNode? focusNode;
  final UndoHistoryController? undoController;
  final TextStyle? style;
  final StrutStyle? strutStyle;
  final int? maxLines;
  final int? minLines;
  final bool expands;
  final bool readOnly;
  final bool? showCursor;
  final TextAlignVertical? textAlignVertical;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final bool autofocus;
  final bool enabled;
  final bool allowImeSuggestions;
  final bool filled;
  final Color? fillColor;
  final BorderRadius? borderRadius;
  final BorderSide focusedBorderSide;
  final String? hintText;
  final EdgeInsetsGeometry contentPadding;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    final idleBorder = borderRadius == null
        ? const prism.NoInputBorder()
        : prism.AppShape.input.copyWith(
            borderRadius: borderRadius,
            borderSide: BorderSide.none,
          );
    final activeBorder = borderRadius == null
        ? const prism.NoInputBorder()
        : prism.AppShape.input.copyWith(
            borderRadius: borderRadius,
            borderSide: focusedBorderSide,
          );
    return prism.TextField(
      controller: controller,
      focusNode: focusNode,
      undoController: undoController,
      maxLines: maxLines,
      minLines: minLines,
      expands: expands,
      readOnly: readOnly,
      showCursor: showCursor,
      textAlignVertical: textAlignVertical,
      autocorrect: allowImeSuggestions,
      enableSuggestions: allowImeSuggestions,
      enableIMEPersonalizedLearning: allowImeSuggestions,
      autofocus: autofocus,
      enabled: enabled,
      style: style,
      strutStyle: strutStyle,
      keyboardType: keyboardType,
      textInputAction: textInputAction,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      decoration: prism.InputDecoration(
        hintText: hintText == null ? null : localizedOf(context, hintText!),
        border: idleBorder,
        enabledBorder: idleBorder,
        focusedBorder: activeBorder,
        disabledBorder: idleBorder,
        errorBorder: idleBorder,
        focusedErrorBorder: activeBorder,
        filled: filled,
        fillColor: fillColor,
        isDense: true,
        contentPadding: contentPadding,
      ),
    );
  }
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
      this.autofocus = false,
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
      this.inputFormatters,
      this.maxLength,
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
  final bool enabled, autofocus, autocorrect, enableSuggestions;
  final ValueChanged<String>? onChanged;
  final FormFieldValidator<String>? validator;
  final AutovalidateMode? autovalidateMode;
  final List<TextInputFormatter>? inputFormatters;
  final int? maxLength;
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
          autofocus: autofocus,
          enableIMEPersonalizedLearning: false,
          autocorrect: autocorrect,
          enableSuggestions: enableSuggestions,
          onChanged: onChanged,
          keyboardType: keyboardType,
          textInputAction: textInputAction,
          inputFormatters: inputFormatters,
          maxLength: maxLength,
          validator: validator,
          autovalidateMode: autovalidateMode,
          minLines: minLines,
          maxLines: maxLines,
          style: style,
          decoration: _inputDecoration(context,
                  hintText: hintText,
                  helperText: helperText,
                  errorText: errorText,
                  counterText: maxLength == null ? null : '')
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
