# AI Subscription Bar 1.14.8

- **Gemini 标签页接入 Flow Music 积分**：自动从本机 Chrome 只读读取 `www.flowmusic.app` 的分片 Supabase Cookie（`sb-sb-auth-token.*`），提取 `access_token` 携带 `Authorization: Bearer` 查询 `/__api/billing/credits`，展示实时积分余额、月度套餐基准（Starter / Plus / Member）、每日免费积分与最近补充时间，并在 Gemini 标签页新增「打开 Flow Music」快捷入口。
- **Chrome Cookie 读取增强**：支持按 Cookie 前缀定位已登录的 Chrome Profile，避免多 Profile 场景下误命中非登录 Cookie。
- **诊断命令增强**：`--check-google` 同步输出 Flow Music 实时积分与套餐档位。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。
