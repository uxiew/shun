# UI-5 服务器面板 6 子页、插件、远程桌面与 AI 模块迁移

2026-12-21，基线 `732be49`。参照冻结版 FlClash `be847366` 与 `prism_ui` `63450c0a`，不改动依赖锁、`android/` 与 `test/ui_rules_test.dart`。

- 服务器面板（R91 · `lib/presentation/server/` 11 个文件 Material 残留由 66 清零至 0）：
  - `server_panel_sheet.dart` 与 `management_style.dart`：服务器面板入口迁移至 `showShunSheet(expanded: true)`；顶部页签条由原生 `TabBar` + `TabBarView` 迁移为横向滚动胶囊条 `ManagementTabStrip`（`ShunFilterChip` / `prism.Chip`）与 `PageView` 双向联动，既支持点击直达又保留左右横滑切换；新增圆角提示条 `ManagementNoticeBanner` 替换各子页原有的 `MaterialBanner`，彻底退役 `ManagementFieldDecoration` 与 `ManagementTabStyle`。
  - `management_card.dart` 与 `management_filter_chip.dart`：新增 `ManagementExpandableTile`（折叠点击区与右侧业务 `trailing` 分离、配 `Glyphs.chevronDown` 旋转指示）替代 `ExpansionTile`，新增 `ManagementDetailRow`（`prism.ListRow`）替代嵌套卡片内的 `ListTile`；`ManagementFilterChip` 直接收口至 `ShunFilterChip`。
  - `server_overview_panel.dart`、`service_manager_panel.dart`、`process_manager_panel.dart`、`docker_manager_panel.dart`、`docker_compose_panel.dart`、`caddy_manager_panel.dart`、`tmux_manager_panel.dart`、`sudo_prompt.dart`：Docker 子页三态切换由内层 `TabBar` 改为不抢横滑手势的 `ChoiceSegments`；进程排序改为 `ShunOptionsRow`，优先级调整改为 `prism.Slider`；tmux socket 选择改为 `ChoiceSegments`，片段填充改为 `ShunOptionsRow`；sudo 口令框收口至 `SecretContent` + `ShunAlertDialog` + `ShunSecretField`；全部搜索框、确认框、表单弹窗与行尾菜单分别迁移至 `ShunTextField`、`showShunDialog` + `ShunAlertDialog` 与 `ShunPopupMenuButton`。
- 插件、远控与 AI 模块（R92 · `lib/presentation/plugins/` 7 个文件 + `lib/presentation/ai/` 5 个文件 Material 残留由 73 清零至 0）：
  - `plugins_screen.dart`、`plugin_detail_screen.dart`、`plugin_session_test_screen.dart`、`remote_connections.dart`、`remote_entry_widgets.dart`、`rustdesk_screen.dart`、`uuremote_screen.dart`：插件诊断与开发者信息折叠块迁移为 Prism 分组折叠卡片，会话测试输入与回车勾选迁移至 `ShunTextField` + `ShunCheckRow`，远控重命名/删除/路线确认/证书信任/回调确认弹窗全部迁移至 `showShunDialog` + `ShunAlertDialog`，行尾更多菜单迁移至 `ShunPopupMenuButton`，二级页跳转全部迁移至 `pushShunPage`。
  - `ai_chat_sheet.dart`、`ai_cli_tools_sheet.dart`、`ai_providers_page.dart`、`ai_panel.dart`、`ai_markdown.dart`：对话消息输入迁移至 `ShunBareTextField`，模型/思考强度/终端输出上传与头部操作菜单全部迁移至 `ShunPopupMenuButton`（配 `Glyphs.picker`），服务商配置 API Key 迁移至 `ShunSecretField`，风险告知、外链确认、命令执行确认、隐私开关、上下文预览、AI CLI 启动（含 `ShunCheckRow` 专属 tmux 勾选）与检测范围弹窗全部迁移至 `showShunDialog` + `ShunAlertDialog`。

验证：`flutter analyze --no-pub` 0 问题；变更文件 `dart format --output=none --set-exit-if-changed` 0 差异；红线与安全门禁全绿，`UI-2`、`UI-3`、`UI-4`、`UI-5` 原生 Material 残留全部为 0；22 组服务器面板、插件、远控、AI、连接借用、安全、本地化与 UI 规则回归测试（221 项）全部通过。
