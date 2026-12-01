# AI Subscription Bar 1.14.1

- **移除 OpenCodex 相关功能**：清理设置中的「启用 OpenCodex 功能」开关、菜单中的 OpenCodex 状态与代理控制/配置导入导出入口及相关检测逻辑。
- **新增服务独立启用开关**：在设置「服务与同步」中新增 **启用 Codex**、**启用 Gemini**、**启用 Antigravity**、**启用 Colab**（默认全部勾选），取消勾选的服务会从顶部切换栏隐藏并停止轮询与缓存，保存时校验至少保留 1 项服务。
- **精简下拉菜单**：`Debug Mode` 及日志目录入口改为仅在 **WorkBuddy** 界面展示；「检查更新…」从下拉菜单移至设置窗口底部。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。若更新后遇到系统权限异常，可在终端运行 `tccutil reset All local.aisubscriptionbar` 后重新授权。
