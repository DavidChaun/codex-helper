# Codex Helper 1.12.2

- **Antigravity 费用估算与模型费率**：只读解析本地 `~/.gemini/antigravity*/conversations/*.db` 会话库，在 Antigravity 菜单下展示「今日」「当前周额度」与日期区间 USD 费用估算，内置 Gemini 4（Hydrogen / Neon / Carbon / Argon）、Gemini 3.x / 2.5 与 Claude 4.x / 5.x（Opus / Sonnet / Haiku / Fable / Mythos）官方费率。
- **Antigravity 输出速率（`tok/s avg`）**：解析 `gen_metadata` 的首字等待（TTFT）与流式输出总耗时（含 `steps` 起止时间回退），按与 Codex 一致的端到端耗时口径展示各模型平均速率与测速样本数。
- **Antigravity iCloud 多设备同步**：复用设置中的「通过 iCloud 同步用量」开关，独立同步至 `iCloud Drive/Codex Helper/AntigravityUsage/v1`（与 Codex 数据隔离），支持跨 Mac 去重合并与按设备筛选，不同步对话内容或凭据。
- **菜单栏服务图标**：状态栏最左侧新增随服务切换的矢量模板图标（Codex 为 OpenAI、Gemini 与 Colab 为 Gemini 四角星标、Antigravity 为拱形 A、WorkBuddy 为终端徽标），自动适配深浅色状态栏。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。
