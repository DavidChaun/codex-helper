# Codex Helper 1.12.0

- 新增 **Google AI Pro** 额度支持，顶部切换栏可在 **Codex / Gemini / Antigravity / Colab / WorkBuddy** 间快速切换，菜单栏实时同步当前所选服务的剩余额度或算力单元。
- **Gemini** 支持自动只读读取 Chrome 登录态（也可在设置中手动覆盖 Cookie）查询 5 小时与每周用量限额，兼容 Relay 分块响应解析。
- **Antigravity** 支持本地语言服务、`agy` CLI（含 Gemini.app 内置路径）与 OAuth 额度查询。
- **Google Colab** 独立为单独标签页，展示算力单元余额、消耗速率与活跃实例，并在设置中支持开关及月度基准配置。
- **WorkBuddy** 拆分为独立标签页，所有服务统一跟随全局刷新间隔设置，并移除菜单中的手动刷新项以保持界面简洁。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。
