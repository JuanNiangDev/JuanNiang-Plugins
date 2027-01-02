<!-- Author: Churnie HXCN -->
# juya_briefing 橘鸦 AI 早报

从 [橘鸦 AI 早报](https://daily.juya.uk/) 获取当期，按原顺序保留摘要、详情、来源链接和配图。插件直接解析正文，无需模型。所有日期和调度时间均按北京时间计算。

## 快速开始

在卷娘的插件设置中填写 `target_groups`。群聊填群号列表，`target_type=private` 时仅向第一项 QQ 发送。默认列表为空。保存后先用私聊预览确认内容。

| 场景 | 推荐配置 | 行为 |
|---|---|---|
| 独立定时 | `delivery_mode=poll` | 默认模式。11:30 自行拉取，未出刊每 5 分钟再查一次，至 14:30 |
| 出刊即发 | `delivery_mode=push`、`send_on_publish=true` | watcher 发现当日新刊后回调卷娘，由插件按群发送 |
| 到点发布 | `delivery_mode=push`、`send_on_publish=false` | 提前缓存，11:30 开始发送。晚于该时间收到的新刊在补发窗口内立即处理 |

`send_time` 默认为 `11:30`。`catchup_hours` 默认为 3，允许在 14:30 这一分钟开始发送。设为 0 仅保留发送当分钟的定时机会。主动即发仍可提前发送。跨日不补昨天。`fallback_enabled=true` 时主动模式未收到回调会在设定时间自行抓取。关闭兜底仍会处理已接收的回调及其缺失的正文。

## 主动模式

同一台 Neo 的 AI 重置监控和早报可以共用一个 [rss-watcher](https://github.com/JuanNiangDev/JuanNiang-RSSHub-Watcher) 容器。每个插件使用独立客户端，订阅同步会替换该客户端的完整列表。已有 AI 监控时，保留它的条目，在 watcher 的 `clients.json` 顶层追加下面的键。主机名、端口和令牌按自己的环境填写。

```json
{
  "neo2-juya": {
    "sync_token": "<早报独立同步令牌>",
    "webhook_url": "http://neo:8091/webhook/juya_briefing",
    "webhook_token": "<Neo Webhook 适配器令牌>"
  }
}
```

1. 在 Neo 启用 Webhook 适配器。使用支持 `daily` 策略的 watcher，加载客户端文件。
2. 在插件中填写 `watcher_url=http://rss-watcher:8080`、`watcher_client=neo2-juya`、`watcher_token`（对应上面的 `sync_token`），设 `delivery_mode=push`。
3. 默认 `active_hours=07:00-15:00`，`watch_interval_minutes=5`。区间左闭右开，间隔范围 1–1440 分钟。这里限制 watcher 抓取时间，实际发送还受插件补发窗口限制。
4. 插件启动及每 5 分钟同步一次订阅。切回 `poll` 或设置插件内 `enabled=false` 会提交空列表。删除客户端或卸载插件前，先保留连接配置完成一次清空同步。

主动模式仍由 watcher 按间隔访问 RSS。首次启动允许投递当天期号。只接收 `source_id=juya` 且链接匹配当日期号模板的 `rss.new_item` 和 `rss.updated_item`。回调先写入数据库，随后异步处理。等待定时发布期间，同期修订替换已缓存正文。进入发送流程后按已生成的分片继续，不自动重发已发送的期号。

## 正文与转发

`feeds` 默认包含 [RSS](https://daily.juya.uk/rss.xml) 和 `https://daily.juya.uk/issues/{date}/`。自建镜像可同时修改两项，RSS 中的链接须匹配期号模板。仅配置期号页时使用定时模式。

| 设置 | 默认值 | 说明 |
|---|---|---|
| `content_source` | `auto` | 优先回调或 RSS 的全文，缺失时拉取期号页。`rss`、`html` 分别固定单一正文来源 |
| `category_allowlist` / `category_blocklist` | 空列表 | 按原分类名完全匹配。先限制包含范围，再排除。空包含列表表示全部 |
| `max_items` | `-1` | 筛选后整期新闻数上限。保留已有用户的显式配置 |
| `include_overview` | `true` | 按筛选后的内容生成概览，编号与详情对应 |
| `include_links` / `links_max` | `true` / `6` | 每条新闻的去重来源链接，报头保留期号和 B 站视频链接 |
| `include_images` / `max_images` | `true` / `-1` | 每条新闻的正文配图，封面不计入 |
| `forward` | `true` | 合并转发。关闭后发送每段最多 1500 字节的纯文本 |
| `forward_max_nodes` | `80` | 按折叠前的报头、概览、详情节点数拆片 |
| `fold_categories` | `false` | 在每片内部将同类新闻折叠为嵌套转发，需协议端支持 |
| `node_nickname` | 橘鸦·AI早报 | 转发节点昵称 |

新闻数、链接数和图片数上限设为 `-1` 表示不限，设为 0 表示不展示对应内容。分类筛选后没有新闻时不发空报。

## 预览、补发与排查

先选择 `manual_action`，再开启 `manual_trigger` 并保存。执行后关闭并保存，下一次再开启。保持开启时重载不会重复执行。插件内 `enabled=false` 会暂停全部发送。

- `preview` 只发往 `preview_user` 指定的 QQ。可用 `manual_date=YYYY-MM-DD` 预览历史期号。留空取今天。预览不写入正式发送记录。
- `check` 为默认操作，检查今天未发目标、续发明确失败的片段。外部 CronJob 也执行此操作。
- `force` 忽略去重，向当前所有目标重新发送今天整期。确认需要重发后再使用。

日志中 `[juya]` 包含期号、目标、发送方式和片号。`pluggin_juya_briefing_inbox` 保存待处理正文，`pluggin_juya_briefing_delivery` 按期号、目标类型和 ID 保存进度。按日清理超过 7 天的发送记录，兼容旧版群缓存。升级前备份配置，升级后允许插件创建这两张表。

| 状态 | 处理 |
|---|---|
| `ready` / `sending` | 等待下一片或正在发送 |
| `retry` / `failed` | 合并转发明确失败时尝试去图展开，仍失败时转为纯文本。文本明确失败后按 30、60、120 秒重试，耗尽后可用 `check` |
| `unknown` | 回执超时或发送中断，暂停该目标，先核对群记录，避免重复 |
| `sent` | 该目标所有片段均收到成功回执 |

网络抓取错误采用 30 秒至 5 分钟的退避，未出刊按 5 分钟再查。定时器每 30 秒检查一次。watcher 的 `accepted` 表示插件已持久化收件，群投递结果以插件日志为准。

权限包括 `onebot11`、`http`、`webhook`、`database`、`timer`、`file`、`cache` 和 `config`。
