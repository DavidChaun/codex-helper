# AI Subscription Bar 1.14.3

- **防止 Antigravity 跨版本升级产生重复计费**：在同步合并阶段对 `antigravity` 来源记录按内容指纹 `id` 归并，避免旧版本（`genUUID`）与新版本（`responseID`）的 `requestKey` 变更导致同一条历史记录被重复计算或触发请求标识冲突告警。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。若更新后遇到系统权限异常，可在终端运行 `tccutil reset All local.aisubscriptionbar` 后重新授权。
