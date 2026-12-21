# UI-6 终端周边弹层、按键设置、输入面板与全库 Prism 收口

2026-12-21，基线 `b6656f7`。参照冻结版 FlClash `be847366` 与 `prism_ui` `63450c0a`，不改动依赖锁、`android/` 与 `test/ui_rules_test.dart`。

- 公共原语收口（`UI-1` 过渡残留由 1 清零至 0）：
  - `lib/presentation/ui/components.dart`：移除过渡期的 `ShunButton.neutralStyleOf`，并为 `tonal` 形态 `ShunButton` 补齐不小于 48dp 的无障碍触控热区（视觉胶囊仍保持 44dp）。
  - `lib/presentation/ui/fields.dart`：扩展 `ShunBareTextField` 支持 `expands`、`readOnly`、`showCursor`、`textAlignVertical`、`allowImeSuggestions`、填充底色与焦点主色边框，统一承载 SFTP 代码编辑器、终端大输入框与屏幕文字快照。
  - `lib/presentation/ui/overlays.dart`：新增单 `Navigator` 下的 `showShunResizableSheet`，使自带拖拽高度手柄的 `ResizableAiPanel` 在不脱离 `AppLockGate` 的前提下彻底告别 `showModalBottomSheet`。
- 终端周边弹层、标签外壳与输入面板统一（R93–R96 · `lib/presentation/terminal/` 13 个文件 Material 残留由 80 清零至 0）：
  - `terminal_screen.dart` 与 `terminal_screen_pane.dart`：新增无描边超椭圆标签胶囊 `TerminalTabChip`（保持 38dp 视觉高度、不小于 48dp 切标签与关闭点击区及 `关闭标签“…”` 读屏提示），替代原生 `InputChip`；新建会话、命令片段、端口转发、AI CLI 工具弹层统一迁移至 `showShunSheet`，AI 面板迁移至 `showShunResizableSheet`，连接失败日志与 AI 服务商配置跳转迁移至 `pushShunPage`，断线/恢复横幅动作按钮统一为 `ShunButton`。
  - `terminal_key_button.dart`、`terminal_input_panel.dart`、`terminal_compose_box.dart`、`terminal_special_keys.dart`：键帽组件由 `TextButton` 收口为自定义按压态 Prism 超椭圆键帽（保持 2dp 内缩与整格触控范围、连发手势及按下加深一层）；按键面板分页 `ChoiceChip` 迁移为无描边胶囊 `_KeyPagePill`；大输入框编辑器、发送/只填入/清空按钮与横屏紧凑态「更多」菜单分别迁移至 `ShunBareTextField`、`ShunButton` 与 `showShunSheet`；快捷键栏「更多」长菜单迁移至 `showShunSheet(expanded: true)`。
  - `terminal_paste_sheet.dart`、`terminal_link_sheet.dart`、`terminal_key_settings_sheet.dart`、`connection_transport_sheet.dart`、`session_tab_actions.dart`、`ghostty_terminal_view.dart`、`terminal_view.dart`：粘贴审查框迁移至 `showShunFormSheet` + `ShunTextField` + `ShunButton`；外链安全确认框、屏幕文字快照与连接方式切换面板迁移至 `showShunSheet`；快捷键设置面板迁移至 `showShunSheet(expanded: true)` + `ShunFilterChip` + `showShunDialog`；会话关闭确认、转发停止确认、mosh 安装确认全部迁移至 `showShunDialog` + `ShunAlertDialog`；终端选区浮层按钮迁移至 `ShunButton`（不触碰 `_EngineViewMount` 与 `flterm.TerminalView` 生命周期）。
- 底层必要兼容壳清点：
  - 全库 `UI-1` 至 `UI-6` 共 6 个批次原生 Material 控件残留均已降至 `0`（由最初 486 项清零至 0 项）；仅保留 `ShunUiHost` + `material_compat.dart` 为 `Scaffold`、`ScaffoldMessenger` / `SnackBar`、`Tooltip` 与输入法文本选择协议提供的必要宿主兼容层。

验证：`dart analyze lib test` 0 问题；变更文件 `dart format --output=none --set-exit-if-changed` 0 差异；红线与安全门禁全绿，`UI-1`、`UI-2`、`UI-3`、`UI-4`、`UI-5`、`UI-6` 原生 Material 残留总计为 0；全库单元与 Widget 回归测试（排除外部容器夹具 `ai-cli-ssh-fixture`，共 2,083 项通过）全部通过。
