# Codex Helper 1.12.1

- 新增 **Antigravity「费用估算 · USD」**：安全只读解析本地 `~/.gemini/antigravity*/conversations/*.db`（WAL 模式零锁冲突），支持按「今日」「当前周额度」与「自选日期区间」统计 Token 消耗与等效 API 美元价值，悬停可查看分模型输入、缓存命中、缓存写入、输出与推理拆解。
- 完整收录 **Gemini 4**（Hydrogen / Neon / Carbon / Argon）、**Gemini 3 / 3.1 / 3.5 / 3.7 / 3.8**、**Claude 4.x / 5.x**（Opus 5.5 / 5 / 4.8 / 4.6 / 4.5、Sonnet 5.5 / 5 / 4.6 / 4.5、Haiku 5.5、Fable / Mythos 5.2 & 5.1）及 GPT 系列参考费率，并新增 `--check-antigravity-usage` 命令行诊断参数。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。
