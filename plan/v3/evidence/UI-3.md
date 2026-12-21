# UI-3 底座加固与主机表单、凭据、代理、Tailscale 迁移

2026-12-21，基线 `bdbb3d7`。参照冻结版 FlClash `be847366` 与 `prism_ui` `63450c0a`，不改动依赖锁、`android/` 与 `test/ui_rules_test.dart`。

- 公共底座加固：
  - `ShunAlertDialog` 通过内部动作作用域让 `actions` 中的 `ShunButton` 自动走 `prism.TextButton` 胶囊与危险色注入，避免调用处漏写 `ShunButtonKind.text` 导致 48dp 高度或 `destructive` 红色失效。
  - `pushShunPage` 在窄屏切换为 FlClash 同款 `prism.CardPageRoute` 横向弹簧推页、宽屏保持 `prism.FadePageRoute`，并补回归测试确认底层非卡片路由的终端 `State` 不重挂、不套 `SnapshotWidget`。
  - `_SheetSurface` 仅在底部抽屉（`bottom == true`）时扣减 `SafeArea`，消除横屏/宽屏居中 `FormSheetRoute` 重复留白。
  - `ShunOptionsRow`、`ShunSwitchRow`、`ShunSectionItem` 单独使用时默认兜底 `ItemPosition.startAndEnd`，彻底消除表单与弹窗中独立选择行退化为 0px 直角方框和多余底边分割线的问题；统一分组、凭据、密钥选择器图标为 `Glyphs.picker`。
  - `ConnectionEventTile` 与 `GitHubManualConfig` 迁出 `ExpansionTile`，展开详情收归同一张分组圆角卡片。
- 页面与弹层迁移：
  - 主机创建与编辑链路（`host_editor.dart`、`host_group_field.dart`、`connection_endpoint_fields.dart`、`connection_type_sheet.dart`、`connect_host.dart`）、凭据/私钥/安全密钥/首次登录/主机指纹弹层（`credential_field.dart`、`identity_editor.dart`、`keychain_sheet.dart`、`ssh_key_import.dart`、`connection_prompts.dart`、`first_login_dialog.dart`、`host_key_dialogs.dart`、`security_key_actions.dart`、`security_key_prompt.dart`）、路线与代理及 Tailscale（`connection_route_editor.dart`、`jump_route_choice_dialog.dart`、`proxy_profiles_page.dart`、`proxy_profile_editor.dart`、`tailscale_catalog_screen.dart`、`tailscale_settings_screen.dart`、`catalog_host_sections.dart`、`catalog_import_sheet.dart`）全部切换为 Prism 公共原语，秘密输入框全程保持 `SecretContent` 与三项输入法禁学标志，`ProxyProfileEditor` 去除双层套盒并对齐 `HostEditor` 页面边距。

验证：`flutter analyze --no-pub` 0 问题；62 个变更 Dart 文件 `dart format --output=none --set-exit-if-changed` 0 差异；`UI-2` 与 `UI-3` 原生 Material 残留均清零；16 组定向与回归测试（232 项）全部通过；40 组浅深色图库导出并目检确认圆角、表面层级与间距一致。
