# ai_reset_monitor

监控 AI 额度重置、重置卡、额度规则变化，以及服务故障和恢复。插件只提供解析与播报能力，**所有信源默认留空**。部署者在 Neo 插件管理页自行填写，下面的地址、账号都是可选示例。只需填写想用的那几行。

## 第一次配置

1. 在 `group_subscriptions` 添加一行 `123456789|codex,claude,antigravity,grok|objective`，把群号换成自己的。
2. 在 `reset_sources` 添加下面这一行，就能从一个接口获取四个平台的重置事件。只关心重置时，状态来源和 X 配置均可留空。

```text
whenreset_json|*|WhenReset|https://data.whenreset.dev/resets.json
```

3. 保存配置。默认首次成功拉取只建立基线，不推送历史消息。若要检查接入情况，先将 `test_group` 填为自己的 `private:QQ号`，保持 `manual_replay_hours=0`，打开 `manual_trigger`。收到诊断后关闭开关。

> **注意**　手动诊断会真实发送消息。`test_group` 留空时会发往第一个订阅群。回放小时数大于 0 时会逐条发送历史提醒。诊断和回放不会更新正常轮询的去重基线。

## 每个来源选择定时或主动

旧配置继续按原有间隔运行。仅使用定时模式时，无需部署 watcher 或启用 Neo Webhook。在 `reset_sources` 中，每个来源只添加一次。

| 示例 | 行为 |
| --- | --- |
| `x_rss\|codex\|示例\|http://rsshub:1200/twitter/user/example` | 卷娘按全局重置轮询间隔读取，保留原有关键词初筛 |
| `poll:15:whenreset_json\|*\|聚合\|https://data.whenreset.dev/resets.json` | 卷娘每 15 分钟读取，仍遵守接口缓存 |
| `poll:10:x_rss:keyword\|codex\|示例\|http://rsshub:1200/twitter/user/example` | 卷娘每 10 分钟读取，先做关键词初筛 |
| `push:5:x_rss:all\|codex\|示例\|http://rsshub:1200/twitter/user/example` | watcher 每 5 分钟检查，新增条目逐条回调，卷娘去重后交给模型判断 |
| `push:5:atom:keyword\|claude\|公告\|https://example.org/feed.atom` | watcher 每 5 分钟检查，卷娘先做关键词初筛，再交给模型 |

- 间隔为 1–1440 的整数分钟。显式指定的间隔独立于全局重置轮询开关。状态页及其备用源沿用状态页设置。旧的 `extra_rss_feeds` 可迁到 `reset_sources` 选择模式。
- `push` 和 `all` / `keyword` 适用于 `x_rss`、`rss`、`atom`。省略筛选后缀沿用旧规则。建议少量重要账号使用 `all` 以捕获短回复，普通时间线使用 `keyword` 控制调用量。模型仍需判断是否相关，消息仍受置信度、群订阅、事件类型和静默时段限制。
- `x_accounts` 使用同一模板时也能逐行指定模式，例如 `push:5:all|codex|example`、`poll:15:keyword|claude|another`。避免同时在两个列表配置同一来源，重复时仅第一行生效。

### 接入 rss-watcher

1. 按独立项目 [rss-watcher](https://github.com/JuanNiangDev/JuanNiang-RSSHub-Watcher) 的 README 部署 Compose 服务。确保 watcher 能访问订阅地址和 Neo，Neo 能访问 watcher。主动抓取使用 watcher 的网络环境。RSSHub 按自身缓存策略刷新，建议检查间隔与缓存时间匹配。
2. 启用 Neo 的 Webhook 适配器并配置令牌。将内网回调地址 `http://<Neo服务名>:8091/webhook/ai_reset_monitor` 和该令牌填入 watcher 的 `clients.json`。为每个实例另设独立的同步令牌。
3. 在插件中设置 `watcher_url`（如 `http://rss-watcher:8080`）、`watcher_client`（客户端标识）、`watcher_token`（同步令牌）。添加主动源并保存。无需在 watcher 中维护来源或单独配置模型。
4. 首次心跳同步已订阅产品的主动源，变更后按心跳同步，每 5 分钟重新核对。首次非空抓取仅建基线。删除、切回定时或关闭插件内总开关会在同步后清除相应订阅及 watcher 未投递条目。停用服务前请先清空主动源并确认同步成功，再移除连接信息或卸载插件。

主动源不参加自动轮询、状态联动和 CronJob 抓取。手动诊断或回放会按原流程直接读取全部匹配来源。Webhook 回执表示条目已过滤、重复或成功写入数据库。模型调用失败时，插件保留待处理条目，约两分钟后重试。可通过 watcher 的订阅状态接口检查基线、最近抓取时间和待投递数量。

主动源使用 `lookback_minutes` 和该来源间隔加 15 分钟两者中的较大值作为有效窗口。watcher 将历史回填记为已见，插件在处理收件箱时再次检查时效，过期帖子不调用模型、不播报。X 条目缺少发布时间时尝试从原帖 ID 恢复时间。历史预告只作为参考，含糊短回复需要原文或直接引用佐证。

## 选择重置来源

`reset_sources` 每行填写 `解析器|产品键或*|显示名|完整地址`。`*` 表示按来源内容识别产品，最终仍按群订阅分发。显示名会出现在通知中。以下示例可单独使用，也可以按需组合。

| 使用场景 | 推荐填写 |
| --- | --- |
| Codex、Claude、Antigravity、Grok | `whenreset_json\|*\|WhenReset\|https://data.whenreset.dev/resets.json` |
| 只看 Antigravity 的最新重置和预告 | `agy_json\|antigravity\|AGY Resets\|https://agyresets.com/api/v1/status` |
| 补充其他产品的重置动态 | `whenaireset_rss\|*\|WhenAIReset\|https://whenaireset.com/feed.xml` |

便于复制的组合示例：

```text
whenreset_json|*|WhenReset|https://data.whenreset.dev/resets.json
agy_json|antigravity|AGY Resets|https://agyresets.com/api/v1/status
whenaireset_rss|*|WhenAIReset|https://whenaireset.com/feed.xml
```

- `whenreset_json` 按 `events` 中的事件 ID、类型、适用范围和生效时间读取。接口中的 `gemini` 对应 `antigravity`，与 `gemini_cli` 分开。忽略预测、静默、待确认和尚未生效的记录。每个实例对同一地址至少间隔 5 分钟请求，失败后间隔 10 分钟再试。多实例可在上游共用缓存。
- `agy_json` 读取最近重置及预告。实际使用该来源时，消息会同时保留数据网站和原始公告链接。
- `whenaireset_rss` 识别标题里的产品和事件类型。`whenreset_rss` 可用于单产品旧版订阅，请填写具体产品键及提供方公布的 RSS 地址。
- `rss`、`atom` 支持自定义 RSS 2.0 / Atom。示例为 `rss|kimi|Kimi 公告|https://example.org/feed.xml`，使用时替换为真实地址。无固定产品的通用订阅可填 `*`，由关键词筛选后交给模型判断。
- 同一条公告在多个来源出现时，优先用原帖 ID 关联。同一分钟的不同帖子各自判断。聚合接口中共用一条原帖的不同发放记录按各自的事件 ID 保留。

### 国内云平台公告

把需要的行填入 `reset_sources`。阿里云百炼的列表与详情位于不同站点，第五栏填写详情地址前缀。

```text
baidu_notices|baidu|百度智能云公告|https://cloud.baidu.com/news/notice
aliyun_notices|aliyun|阿里云百炼公告|https://help.aliyun.com/zh/model-studio/product-announcements|https://www.aliyun.com/notice
```

列表按公告链接去重。新条目命中千帆、文心、Coding Plan、Token Plan 或额度相关词时，再读取百度正文或阿里云静态摘要。列表仅标日期，回看窗口额外覆盖一天，避免漏掉当天晚些时候发布的公告。模型只在有明确额度或刷新规则变化时提醒，纯调价和促销会跳过。阿里云摘要可能不包含全部条款。

## 订阅 X 时间线

只配置 RSS 也可以使用。插件不会登录 X，也不会自行请求其他站点补全文本。需要及时识别回复中的简短确认时，请选择能提供回复和上下文的订阅服务。

在 `x_rss_template` 填写**一条**可从 Neo 访问的地址模板，保留 `{handle}`。已有自建 RSSHub 时可用下例，容器名及端口请按部署情况修改。

```text
http://rsshub:1200/twitter/user/{handle}
```

也可按需选用公开时间线模板 `https://fxtwitter.com/{handle}/feed.xml`。两个模板都不会自动启用。若仅个别账号需要独立地址，可直接在 `reset_sources` 填一行 `x_rss|codex|@OpenAIDevs|http://rsshub:1200/twitter/user/OpenAIDevs`。

在 `x_accounts` 按 `产品键|账号名` 添加关注对象。以下包含团队及个人账号，建议只选与订阅产品直接相关的账号。

```text
codex|OpenAIDevs
codex|thsottiaux
claude|ClaudeDevs
claude|claudeai
claude|bcherny
claude|AnthropicAI
antigravity|antigravity
antigravity|_mohansolo
grok|grok
grok_bot|bot
qoder|qoder_ai_ide
glm|Zai_org
kimi|Kimi_Moonshot
opencode|opencode
commandcode|CommandCodeAI
ollama|ollama
aliyun|alibaba_cloud
baidu|Baidu_Inc
qwen|alibaba_qwen
deepseek_ai|deepseek_ai
minimax|MiniMax__AI
byteplus|BytePlusGlobal
```

有权限获取回复的 RSSHub 实例可试用 `http://rsshub:1200/twitter/user/{handle}/includeReplies=1&includeRts=0&includeReplyContext=1`。认证在 RSS 服务端设置，不要把登录态放进订阅地址。详见 [RSSHub X 路由](https://github.com/DIYgod/RSSHub/blob/master/lib/routes/twitter/user.ts)。

## 选择服务状态来源

`status_sources` 每行填写 `解析器|状态产品键|显示名|完整地址`。只监控故障时，重置来源和 X 配置均可留空，在分群订阅中选择 `status_all` 或具体状态产品键。

```text
statuspage_json|openai_status|OpenAI Status|https://status.openai.com/api/v2/incidents.json
statuspage_json|claude_status|Claude Status|https://status.claude.com/api/v2/incidents.json
status_rss|deepseek_status|DeepSeek Status|https://status.deepseek.com/history.rss
status_rss|minimax_status|MiniMax Status|https://status.minimax.io/feed.rss
opencode_html|opencode_status|OpenCode Status|https://status.opencode.ai/
upptime_json|commandcode_status|Command Code Status|https://raw.githubusercontent.com/CommandCodeAI/commandcode-status/master/history/summary.json
```

- `opencode_html` 读取页面当前状态。`upptime_json` 适用于只监控一项服务的 Upptime 摘要。两者只在正常和异常之间切换时提醒，时间表示插件观察到变化的时刻。

- `statuspage_json` 按事故读取阶段、影响和组件变化。若源提供组件 ID，可在行尾追加 `|同站组件摘要地址`，仅补充该事故关联的组件。没有关联组件时不请求摘要。
- `status_rss` 读取故障订阅和同站 `/incidents/` 详情。也可选用 `https://status.openai.com/feed.rss` 或 `https://status.claude.com/history.rss`。同一服务建议只选一种接口，避免不同格式的事故标识导致重复通知。
- 想在主源请求或解析失败时切换到备用源，可在同产品主源后添加带 `fallback:` 前缀的行。多个备用源依次尝试，每轮从主源开始。主源返回正常时不会请求备用地址。主备共用冷启动基线。

```text
statuspage_json|openai_status|OpenAI Status|https://status.openai.com/api/v2/incidents.json
fallback:status_rss|openai_status|OpenAI RSS|https://status.openai.com/feed.rss
status_rss|deepseek_status|DeepSeek Status|https://status.deepseek.com/history.rss
fallback:status_rss|deepseek_status|DeepSeek RSS|https://status.deepseek.com/feed.rss
fallback:deepseek_entireweb|deepseek_status|Entireweb|https://www.entireweb.com/zh-cn/status/deepseek
```

以下为第三方监测，可按需另选。未加前缀时每一行都是独立来源。未填写时不会自动访问它们。

```text
deepseek_entireweb|deepseek_status|Entireweb|https://www.entireweb.com/zh-cn/status/deepseek
grok_statusgator|grok_status|StatusGator|https://statusgator.com/services/grok
```

第三方监测只在观测状态改变时提醒。观测起止时间可能与实际影响时间不同。`deepseek_entireweb_threshold` 设定每小时报错数阈值，默认 50。

## 分群订阅与播报

`group_subscriptions` 每行填写 `群号|订阅键|可选风格`。同一个群可用逗号组合多个键。没有订阅群时不自动抓取。

```text
123456789|all|both
234567890|codex,claude,antigravity|major_persona
345678901|reset_all,deepseek_status|objective
456789012|status_all|persona
```

- `all` 订阅所有已配产品。`reset_all` 包含 `codex`、`antigravity`、`claude`、`grok`、`grok_bot`、`glm`、`qoder`、`kimi`、`gemini_cli`、`cursor`、`opencode`、`commandcode`、`ollama`、`aliyun`、`baidu`、`qwen`、`deepseek_ai`、`minimax`、`byteplus`。
- `status_all` 包含 `openai_status`、`claude_status`、`deepseek_status`、`grok_status`、`opencode_status`、`commandcode_status`、`minimax_status`。旧键 `deepseek` 仍表示服务状态，订阅额度提醒请用 `deepseek_ai`。
- `summary_style` 默认 `both`。可选客观快报 `objective`、人格播报 `persona`、合并到一条消息 `both`，或仅重大事件追加人格播报 `major_persona`。
- `notify_event_kinds` 可选择已执行重置 `direct_reset`、重置卡 `banked_reset`、预告 `scheduled_reset`、规则变更 `rule_change`。
- 重置消息保留原始公告、适用范围与生效条件。状态消息优先说明当前影响、遗留风险和处置建议，再列出关键变化。各条通知保留机器人零宽标记。

## 运行设置

| 配置项 | 作用 |
| --- | --- |
| `enabled` / `cold_start_skip_history` | 总开关与首次同步跳过历史记录。显示名修改和列表重排不改变基线。 |
| `poll_interval_minutes` | 重置信源默认每 60 分钟轮询，0 关闭该定时轮询。 |
| `status_poll_interval_minutes` / `status_incident_poll_minutes` | 状态默认 20 分钟，故障期间 3 分钟。前者填 0 跟随主轮询，后者填 0 关闭加速。 |
| `status_trigger_x` / `status_only_start_and_resolved` | 状态变化时联动重置轮询，或仅通知事故初次发现与恢复。 |
| `lookback_minutes` | 默认回看 60 分钟。重置短回复可参考此前 72 小时的同产品记录，故障仅使用自身时间线。 |
| `quiet_hours` | 北京时间静默区间，如 `01:00-07:30`，结束后补发。 |
| `foreign_proxy` / `cn_proxy` | 外部信源与 DeepSeek 状态页的代理，留空直连。 |
| `direct_hosts` | 需要跳过代理的域名，每行一个，按完整主机名匹配，如 `status.openai.com`。 |
| `text_provider_id` / `fallback_provider_id` | 主、备文本模型。未指定主模型时使用当前激活模型。非结构化公告需要模型判断。 |
| `llm_min_interval` / `llm_timeout` / `llm_confidence_min` | 模型请求间隔、超时秒数和置信度门槛。 |
| `max_msg_chars` / `status_max_msg_chars` / `allow_llm_auto_summary_len` | 重置与故障消息的字数预算及状态摘要长度控制。保留完整署名和链接，短预算下可能超出。 |

## 从 1.x 升级

1. 先记录原有群订阅、模型和轮询设置。升级后确认面板出现 `reset_sources`、`status_sources`、`x_accounts` 和 `x_rss_template`。手动覆盖安装时，请同步更新配置声明并迁移自己的值。
2. 原有聚合站、状态页、FxTwitter 和 X Cookie 开关不再选择来源。按上文重新填写所需地址和账号。插件不再读取 `x_cookies`，可从旧配置移除。
3. `extra_rss_feeds` 仍接受 `产品键|地址` 和单独地址。迁到新列表后删除对应旧行。已有数据库可保留，新信源首次同步默认建立基线，建议运行一次手动诊断。

## 数据来源与致谢

启用对应解析器并填写地址后，相关数据由所选服务提供。公开重置记录不能说明个人账户的剩余额度或下次刷新时间。

- 使用 [WhenReset](https://whenreset.dev/) 时，AI 额度重置数据由 WhenReset 提供。参见 [API 文档与请求频率](https://whenreset.dev/api?lang=zh-cn)。
- 使用 [AGY Resets](https://agyresets.com/) 时，Antigravity 重置记录由 AGY Resets 提供。播报保留来源站点及可用的 X 原帖。
- 其他可选来源包括 [WhenAIReset](https://whenaireset.com/)、[FxTwitter](https://fxtwitter.com/)、[Entireweb](https://www.entireweb.com/) 和 [StatusGator](https://statusgator.com/)。各服务的覆盖范围及更新频率由提供方决定。
