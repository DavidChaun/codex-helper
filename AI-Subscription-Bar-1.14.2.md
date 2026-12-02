# AI Subscription Bar 1.14.2

- **修复 Antigravity 用量统计漏算**：改为按单次请求的唯一 `responseID` 去重（不再使用同一轮多步工具调用共享的 `genUUID`），并在读取活跃会话 SQLite WAL 副本时增加只读失败回退，解决多步调用漏统及活跃会话被跳过的问题。
- **合并同名多 UUID 同步设备**：统计来源列表中相同设备名（`deviceName`）的多个历史 `deviceID` 自动合并为一项，单选该设备时聚合其名下所有记录。
- **优化 Sparkle 更新后重启体验**：Sparkle 更新完成后自动重置 TCC 权限并重新启动应用。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。若更新后遇到系统权限异常，可在终端运行 `tccutil reset All local.aisubscriptionbar` 后重新授权。
