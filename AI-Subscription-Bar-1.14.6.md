# AI Subscription Bar 1.14.6

- **WorkBuddy 在线模型目录实时同步**：移除对本地 WorkBuddy 客户端缓存与内置 `product.json` 的依赖，直接通过在线接口（`/console/enterprises/personal/models` 与 `/v3/config`）拉取最新可用模型（如 MiniMax M4 等新上线模型），支持 5 分钟内存缓存、401 自动刷新 Token，以及手动刷新和 T3 Code 导入时强制拉取最新目录。
- **诊断输出增强**：`--check-workbuddy` 现会直接打印模型来源与完整模型列表，便于快速核验线上模型。

支持 Apple Silicon（M 系列）Mac，macOS 15 或以上。
