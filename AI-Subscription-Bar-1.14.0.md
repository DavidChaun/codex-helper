# AI Subscription Bar 1.14.0

- **内置 Antigravity Session Inspector 插件与一键注入**：在 Antigravity 菜单新增 **Inject Session Inspector Plugin** 勾选项，支持一键安装或卸载内置的 `session-inspector` 插件至 `~/.gemini/config/plugins/session-inspector`（含 MCP 服务、`dist/server.cjs`、`dist/app.html` 与 `/ctx` 技能），自动配置 `bin/start.sh` 可执行权限，可在 Antigravity 中实时查看会话上下文用量、缓存命中率、轮次耗时、费用估算及已加载的技能/规则/插件/MCP 状态。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。若更新后遇到系统权限异常，可在终端运行 `tccutil reset All local.aisubscriptionbar` 后重新授权。
