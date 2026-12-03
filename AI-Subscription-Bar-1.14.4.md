# AI Subscription Bar 1.14.4

- **非当前标签订阅固定 10 分钟静默刷新**：对设置中已勾选但未在当前状态栏展示的订阅（Codex / Gemini / Antigravity / Colab）新增固定 10 分钟后台定时器静默刷新，后台更新不重绘当前状态栏与下拉菜单；未勾选的订阅不触发刷新。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。若更新后遇到系统权限异常，可在终端运行 `tccutil reset All local.aisubscriptionbar` 后重新授权。
