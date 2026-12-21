# UI-4 SFTP 文件页、多选、弹窗、代码编辑器与端口转发迁移

2026-12-21，基线 `5173170`。参照冻结版 FlClash `be847366` 与 `prism_ui` `63450c0a`，不改动依赖锁、`android/` 与 `test/ui_rules_test.dart`。

- 公共原语补强：
  - `lib/presentation/ui/fields.dart` 新增无框等宽输入原语 `ShunBareTextField`（将 `prism.TextField` 的直接调用全部收口至 `fields.dart`，保持 `SecretContent` 静态扫描与三项输入法禁学标志一致），并为 `ShunTextField` / `ShunTextFormField` 补齐 `autofocus`、`maxLength`、`inputFormatters`、`hint` 与 `isDense` 支持。
  - `lib/presentation/ui/controls.dart` 为 `ShunPopupMenuButton` 增加 `placement` 锚点对齐参数，并将 `ShunCheckbox` 收敛为带键盘空格/回车激活和单一 `Semantics` 容器的 Prism 多选框节点。
- SFTP 与端口转发页面迁移（`lib/presentation/sftp/` 全部 6 个文件 Material 残留由 47 清零至 0）：
  - `sftp_screen.dart` 与 `sftp_screen_pane.dart`：主机连接面板与单栏多远端来源切换面板迁移至 `showShunSheet`；双栏来源切换胶囊与文件行尾操作菜单迁移至 `ShunPopupMenuButton`（配 `Glyphs.picker` 选择器箭头与红色危险分组 `删除`）；多选勾选框迁移至 `ShunCheckbox`，多选操作栏与传输取消按钮迁移至 `prism.IconButton`；大文件下载、远端文件变更覆盖、移动/跨服路由/手机中转、单删/批删与新建/重命名/解压/压缩输入弹窗全部迁移至 `showShunDialog` + `ShunAlertDialog`；文件查看/编辑从 `Dialog.fullscreen` 迁移至 `pushShunPage`。
  - `sftp_transfer_dialogs.dart` 与 `sftp_permissions_dialog.dart`：同名文件替换（`destructive: true`）、断点续传三动作堆栈弹窗与 Unix 八进制权限表单弹窗全部迁移至 `showShunDialog` + `ShunAlertDialog` + `ShunTextFormField`。
  - `sftp_editor.dart`：代码编辑区切换至 `ShunBareTextField`（保留 `CodeTextController` 语法/搜索高亮、`UndoHistoryController`、双指缩放字号与 `RenderEditorLineNumbers` 真实光标行高对齐），页内搜索面板切换至 `ShunTextField` + `Glyphs.clearField` + `ShunOptionsRow`，未保存退出确认切换至 `ShunAlertDialog(destructive: true)`。
  - `port_forward_sheet.dart`：目标主机切换抽屉迁移至 `showShunSheet` 并换用 `Glyphs.picker`，本地端口/远端主机/远端端口输入框去除双层套盒并迁移至 `ShunTextField` + `FormGap`。

验证：`flutter analyze --no-pub` 0 问题；变更文件 `dart format --output=none --set-exit-if-changed` 0 差异；红线与安全门禁全绿，`UI-2`、`UI-3`、`UI-4` 原生 Material 残留全部为 0；17 组 SFTP、端口转发、编辑器、分层、安全与 UI 规则回归测试（178 项）及 R90 浅深色视觉图库（10 组、32 张截图）全部通过并完成目检。
