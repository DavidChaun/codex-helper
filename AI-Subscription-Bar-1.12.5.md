# AI Subscription Bar 1.12.5

- **更名与全新应用图标**：应用正式更名为 **AI Subscription Bar**（同步更新菜单、偏好设置与实时额度面板标题），并启用全新深色磨砂额度环 + AI 星标应用图标；保留原 Bundle ID（`local.codex.quota-bar`），历史设置、iCloud 用量同步与 Sparkle 自动更新均可平滑继承。
- **修复偏好设置与日期查询窗口**：改用原生 `NSWindow` 与实色原生标题栏，解决标题栏透明重影以及点击红叉关闭按钮无响应的问题。
- **优化 macOS 27 菜单底部留白**：减少菜单打开态下的冗余整表重绘，收紧底部「退出 AI Subscription Bar」下方的多余留白。
- **WorkBuddy 状态栏文案调整**：菜单栏剩余积分前缀由 `WB` 改为 `credits`。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。若重新安装或更新后出现系统权限异常，可在终端运行 `tccutil reset All local.codex.quota-bar` 后重新授权。
