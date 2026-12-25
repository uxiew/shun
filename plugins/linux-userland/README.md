# plugins/linux-userland（仅评估，未启用）

按 `R47` 停止条件（「AGENTS 写了不下载后执行 native：根文件系统下载后执行要单独 ADR 和所有者授权，没有就只做本地 Shell」），本目录仅保留架构与合规评估入口，**不包含任何下载、解包或执行外部根文件系统的代码**。

- 完整评估结论（下载来源、SHA-256 与 PGP 校验、包体积、Android 10+ W^X 与 Android 12+ 子进程限制、GPL/LGPL 源码义务）：见 [`docs/decisions/local-shell-and-linux-userland.md`](../../docs/decisions/local-shell-and-linux-userland.md)。
- 已落地的独立本地终端插件：见 [`plugins/local-shell/`](../local-shell/README.md)。
