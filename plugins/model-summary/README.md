# model-summary AI 模型与数据集总结插件

从原 `repo-intro` 拆分的独立插件，专注 **Hugging Face（含 `hf-mirror`）** 与 **ModelScope（魔搭）** 的模型、数据集与在线应用（Space / Studio）识别、头像拉取与动态高度卡片总结。

## 特性
- **全形态覆盖**：支持 LLM 对话推理（含 `modeldb` 峰谷计价/上下文阶梯）、TTS 语音合成、ASR 语音识别、3D 内容生成、开放权重无定价模型、Datasets 与 Spaces/Studios。
- **双平台组织/个人头像拉取**：
  - Hugging Face 自动依次探测 `/api/organizations/{owner}/overview` 与 `/api/users/{owner}/overview`。
  - ModelScope 优先取 `Data.Organization.Avatar`，个人账户自动回退 `Data.Avatar`。
- **动态高度 C-1 卡片**：支持多行定价/切分条自动撑高（`full_page = true`），右上角展示无 emoji 扁平矢量平台徽标。
