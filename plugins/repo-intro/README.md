# 仓库介绍插件 (repo-intro)

多平台代码托管资源自动解析与总结插件（AI 模型/数据集已拆分至独立插件 `model-summary`）。

## 支持平台与资源类型
- **支持平台**：GitHub、Gitee、GitCode、AtomGit、GitLab（默认 `gitlab.com` + 可配置自建 `gitlab_hosts`）、Gitea（默认 `codeberg.org` + 可配置自建 `gitea_hosts` 及白名单 `gitea_whitelist`）。
- **支持资源类型**（默认对全部平台开启，可在配置页分别开关）：
  - **仓库主页**：抓取官方元信息与 README，生成仓库 T2I 信息卡并附关键附图。
  - **Issue**：抓取 Issue 正文与高价值评论，生成 **Issue 专属 T2I 卡片**。
  - **PR / MR**：抓取变更统计（`+/-`、文件数、分支流向）与改动文件清单，生成 **PR 专属 T2I 卡片**。
  - **目录（Tree）**：归纳目录结构与模块职责，配合 **仓库 T2I 信息卡** 输出。
  - **代码文件（Blob / 行范围 `#L10-L20`）**：解析文件内容/切片并输出代码总结与 **仓库 T2I 信息卡**。

## 卡片模板
- `1`：均衡层次版（默认，底部 4 栏展示 Stars / Forks / Open Issues / Language，右上角展示官方平台徽标）。
- `2`：极简大字名片对比版（可切换到第二套模板）。
