# AI Subscription Bar 1.14.5

- **Antigravity 页面精简与 Claude 双圆环卡片**：将原先的 `Claude and GPT models` 大卡片收拢为一张紧凑的 **Claude** 双圆环卡片（左右并排展示 5 小时与 7 天余量及重置时间），并移除状态栏分组切换项，Antigravity 状态栏固定展示 Gemini Models 额度。
- **Colab 整合进 Antigravity 页面**：取消顶部独立的 Colab 标签页与状态栏入口，将 Google Colab 算力余额直接整合至 Antigravity 页面内展示并联动刷新（仍可在设置中开关显示）。
- **WorkBuddy 浏览器 OAuth 登录与费率更新**：支持在账号池中直接通过浏览器完成 WorkBuddy 登录并保护加密会话，同步更新内置 GPT 费率表。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。若更新后遇到系统权限异常，可在终端运行 `tccutil reset All local.aisubscriptionbar` 后重新授权。
