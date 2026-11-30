# Codex Helper 1.12.2

- **菜单栏服务图标**：状态栏最左侧新增随服务切换的矢量模板图标（Codex 为 OpenAI 图标、Gemini 与 Colab 为 Gemini 四角星标、Antigravity 为拱形 A 标志、WorkBuddy 为终端徽标），自动适配深浅色状态栏。
- **Antigravity 输出速率（`tok/s avg`）**：解析本地 `gen_metadata` 原生流式输出耗时与 `steps` 首尾时间回退，在每个模型下展示 `tok/s avg` 及测速样本数。
- **Antigravity iCloud 多设备同步**：沿用设置中的「通过 iCloud 同步用量」开关，独立同步至 `iCloud Drive/Codex Helper/AntigravityUsage/v1`（与 Codex 数据隔离），支持跨 Mac 去重汇总及按设备筛选，不同步对话内容。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。
