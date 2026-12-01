# AI Subscription Bar 1.13.0

- **彻底完成品牌与底层标识更名**：主程序源码与进程名全面切换为 **AISubscriptionBar**，Bundle ID 升级为 `local.aisubscriptionbar`，GitHub 仓库与 Sparkle 更新源同步切换至 `ai-subscription-bar`。
- **存储与同步路径独立化**：本机缓存、WorkBuddy 账号池、iCloud 多端同步目录、实时额度面板缓存与 Debug 日志目录统一迁至 `AI Subscription Bar` / `local.aisubscriptionbar` 命名空间。
- **无感自动数据迁移**：首次启动新版本时，会自动从旧版 Codex Helper 的偏好设置（`local.codex.quota-bar`）、本机 `Application Support` 目录与 iCloud 历史目录拷贝保留全部配置与用量记录，不丢失数据。
- **仓库结构整理**：归档历史版本发布说明至 `docs/releases/`，重写 README 文档。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。首次以新 Bundle ID 启动时系统会重新请求一次权限；若后续更新遇到权限异常，可在终端运行 `tccutil reset All local.aisubscriptionbar` 后重新授权。
