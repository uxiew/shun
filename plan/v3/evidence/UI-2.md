# UI-2 设置、片段与连接首页

2026-12-21。基线 `d3aa8d5`，冻结参考同 [UI-1](UI-1.md)。本批只迁移指定页面、公共说明入口和对应的面板、对话框、路由，不代表所有嵌入页面完成迁移。

## 验收要点

- 设置与连接页复用同一 Navigator 上的 Prism 弹层；普通二级页走 FadePageRoute，不给 HomeShell 或终端加截图转场。Tailscale 设置继续走 showNonModalPanel。主机编辑器的关闭仍经过未保存检查。
- 主机菜单、编辑器和主题选择器在默认半屏下会把常用操作挤到屏外，改为优先展开；短面板仍按内容展示。日志的删除确认保留取消焦点，恢复备份的替换操作不设为默认。口令框仍处于防截屏区域。
- 片段的置顶目标栏用不透明页面底色遮住滚动内容。行尾菜单使用 Prism：冻结版菜单项是数据，不接受 Widget key，`delete-snippet-<id>` 保留在对应片段的弹出菜单上，原按 key 点击删除并二次确认的测试仍执行。另测按文字选择、取消、编辑校验和滚动后的目标位置。
- 指定的 13 个实现文件已检查，无裸 Material 输入框、按钮、弹窗、上滑面板、下拉菜单、勾选、筛选或页面路由调用。复用既有中英文词条；未改翻译表、锁文件、Android、主导航层级或 UI 规则上限。

## 复跑

按开发手册初始化环境。图库和全量命令分开执行：两次 Flutter 命令同时构建本机原生资产时曾出现 `otool` 找不到 `libghostty.dylib`，未用该次结果作证。

```bash
flutter analyze --no-pub
dart format --output=none --set-exit-if-changed $(git diff --name-only d3aa8d5 -- '*.dart')
flutter test --no-pub -j 4 --exclude-tags ai-cli-ssh-fixture
SHUN_UI_GALLERY="$(mktemp -d)" flutter test --no-pub -j 4 --exclude-tags ai-cli-ssh-fixture test/ui_gallery_test.dart --name 'UI-2 |连接首页：会话状态|连接首页：主机操作面板|设置页：外观|云端备份 WebDAV|云端备份 S3'
```

首轮全量有 5 项失败：4 项仍在旧 BottomSheet 中取说明文字，1 项单独装失败页的测试宿主缺 ViewScope。修正选择器和测试宿主后，包含原文、UI 规则、反例、安全与本地化的定向回归 84 项通过。

最终静态检查无问题；40 个改动的 Dart 文件格式检查无差异。全量 2,081 通过、371 跳过、0 失败，用时 4 分 18 秒。比 UI-1 多出的 8 个跳过项是新增的 4 组浅深色图库场景，已在设置图库目录后另跑。

图库单跑 18 项，检查 17 组浅深色对照图，包含连接首页、主机菜单与详情、设置、主题面板、云端备份 WebDAV / S3、备份口令、日志与说明、片段列表、滚动置顶、菜单、编辑校验、执行及删除确认。取样视口未见布局溢出、双层描边或操作文案截断；列表和主题网格在视口边缘可继续滚动。

全量测试后重新生成的 34 张 PNG 与已目检文件逐字节一致。本轮是 macOS 上的 Flutter 测试，不是 Pixel 9 Pro 验收。未运行设备脚本或实测 Android 键盘、读屏、平台窗口防截屏、实际远端连接及账号授权。跳过和排除均不计通过。
