-- ====================================================================
-- group-relay 跨群插件出站消息合并转发插件
-- --------------------------------------------------------------------
-- 依赖主程序 PluginEngine 的 on_outbound_message(ev) 钩子：
--   仅捕获由其它插件成功发出的出站消息（不捕获 Agent 闲聊/人工发言）。
--   按「目标群 dst_group_id」建桶攒批，默认 60s 叠加防抖延时（sliding），
--   可切换固定延时（fixed），最终统一以合并转发聊天记录投递。
-- ====================================================================

local jn = require("jn")

---@diagnostic disable: undefined-global

local PLUGIN_NAME = "group-relay"

-- --------------------------------------------------------------------
-- 配置读取辅助
-- --------------------------------------------------------------------
local function cfg_bool(key, default)
    local v = jn.config.get(key)
    if v == nil then return default end
    return v ~= false and v ~= "false" and v ~= "0"
end

local function cfg_num(key, default)
    local v = jn.config.get(key)
    if v == nil or v == "" then return default end
    local n = tonumber(v)
    if n == nil then return default end
    return n
end

local function cfg_string(key, default)
    local v = jn.config.get(key)
    if v == nil or v == "" then return default end
    return tostring(v)
end

local function cfg_list(key)
    local v = jn.config.get(key)
    if type(v) ~= "table" then return {} end
    local out = {}
    for _, item in ipairs(v) do
        local s = tostring(item or ""):gsub("^%s+", ""):gsub("%s+$", "")
        if s ~= "" then out[#out + 1] = s end
    end
    return out
end

local function trim(s)
    return tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

-- --------------------------------------------------------------------
-- 插件名与常用别名归一化
-- --------------------------------------------------------------------
local PLUGIN_ALIASES = {
    ["*"] = "*",
    ["all"] = "*",
    ["wechat"] = "wechat-article-summary",
    ["wx"] = "wechat-article-summary",
    ["公众号"] = "wechat-article-summary",
    ["wechat-article-summary"] = "wechat-article-summary",

    ["github"] = "repo-intro",
    ["repo"] = "repo-intro",
    ["git"] = "repo-intro",
    ["code"] = "repo-intro",
    ["repo-intro"] = "repo-intro",

    ["hf"] = "model-summary",
    ["ms"] = "model-summary",
    ["huggingface"] = "model-summary",
    ["modelscope"] = "model-summary",
    ["model"] = "model-summary",
    ["魔搭"] = "model-summary",
    ["model-summary"] = "model-summary",

    ["x"] = "x-status-summary",
    ["twitter"] = "x-status-summary",
    ["x-status-summary"] = "x-status-summary",

    ["bili"] = "bilibili-summary",
    ["bilibili"] = "bilibili-summary",
    ["b站"] = "bilibili-summary",
    ["哔哩哔哩"] = "bilibili-summary",
    ["bilibili-summary"] = "bilibili-summary",

    ["arxiv"] = "arxiv-summary",
    ["arxiv-summary"] = "arxiv-summary",

    ["juya"] = "juya_briefing",
    ["juya_briefing"] = "juya_briefing",

    ["daily"] = "daily_analysis",
    ["daily_analysis"] = "daily_analysis",
}

local function normalize_token(raw_tok)
    local t = trim(raw_tok):lower()
    if t == "" then return nil end
    -- 支持写法: <plugin>:reply / <plugin>:normal / reply / 回复
    local base, mode = t:match("^([^:]+):([^:]+)$")
    if not base then
        base, mode = t, "any"
    else
        base = trim(base)
        mode = trim(mode)
    end
    if base == "reply" or base == "回复" then
        return { plugin = "*", mode = "reply" }
    end
    local mapped = PLUGIN_ALIASES[base] or base
    if mode ~= "reply" and mode ~= "normal" and mode ~= "any" then
        mode = "any"
    end
    return { plugin = mapped, mode = mode }
end

local function parse_rules()
    local raw_rules = cfg_list("rules")
    local parsed = {}
    for _, line in ipairs(raw_rules) do
        -- 格式: src_group | types_csv | dst_groups_csv
        local parts = {}
        for seg in (line .. "|"):gmatch("([^|]*)|") do
            parts[#parts + 1] = trim(seg)
        end
        if #parts >= 3 then
            local src = trim(parts[1])
            local types_csv = parts[2]
            local dsts_csv = parts[3]
            local matchers = {}
            for tok in (types_csv .. ","):gmatch("([^,]*),") do
                local m = normalize_token(tok)
                if m then matchers[#matchers + 1] = m end
            end
            local targets = {}
            for d in (dsts_csv .. ","):gmatch("([^,]*),") do
                local gid = tonumber(trim(d))
                if gid and gid > 0 then targets[#targets + 1] = gid end
            end
            if src ~= "" and #matchers > 0 and #targets > 0 then
                parsed[#parsed + 1] = {
                    src = src,
                    matchers = matchers,
                    targets = targets,
                }
            end
        end
    end
    return parsed
end

local function rule_matches(ev, rule)
    local src_gid = tostring(ev.group_id or "")
    if rule.src ~= "*" and rule.src ~= src_gid then
        return false
    end
    local pname = tostring(ev.source_plugin or ""):lower()
    local is_reply = (ev.is_reply == true)
    for _, m in ipairs(rule.matchers) do
        local plugin_ok = (m.plugin == "*") or (m.plugin == pname)
        if plugin_ok then
            if m.mode == "any" then return true end
            if m.mode == "reply" and is_reply then return true end
            if m.mode == "normal" and not is_reply then return true end
        end
    end
    return false
end

-- --------------------------------------------------------------------
-- 内容清洗与节点构造（兼容普通消息、CQ、合并转发节点）
-- --------------------------------------------------------------------
local function clean_segments(segs, strip_reply)
    if type(segs) ~= "table" then return {} end
    local out = {}
    for _, s in ipairs(segs) do
        if type(s) == "table" then
            if strip_reply and s.type == "reply" then
                -- 源群消息 ID 在目标群不存在，剥离引用段避免发送报错
            else
                out[#out + 1] = s
            end
        end
    end
    return out
end

local function extract_content_signature(ev, items_text)
    local raw = tostring(items_text or ev.raw_message or "")
    -- 去除空白并截断生成轻量指纹
    local norm = raw:gsub("%s+", "")
    if #norm > 160 then norm = norm:sub(1, 160) end
    return norm
end

local function build_items_from_event(ev)
    local strip_reply = cfg_bool("strip_reply_segment", true)
    local attach_hdr = cfg_bool("attach_source_header", false)
    local src_tag = string.format("[来自群 %s · %s]", tostring(ev.group_id or "?"), tostring(ev.source_plugin or "plugin"))

    local items = {}
    if ev.send_kind == "forward" and type(ev.nodes) == "table" then
        for _, n in ipairs(ev.nodes) do
            if type(n) == "table" then
                local content = n.content
                if type(content) == "table" then
                    local cleaned = clean_segments(content, strip_reply)
                    if #cleaned > 0 then
                        if attach_hdr then
                            table.insert(cleaned, 1, { type = "text", data = { text = src_tag .. "\n" } })
                        end
                        items[#items + 1] = {
                            user_id = n.user_id,
                            nickname = n.nickname,
                            segments = cleaned,
                        }
                    end
                elseif content ~= nil and tostring(content) ~= "" then
                    local txt = tostring(content)
                    if attach_hdr then txt = src_tag .. "\n" .. txt end
                    items[#items + 1] = {
                        user_id = n.user_id,
                        nickname = n.nickname,
                        segments = { { type = "text", data = { text = txt } } },
                    }
                end
            end
        end
    else
        local segs = clean_segments(ev.message, strip_reply)
        if #segs == 0 and ev.raw_message and ev.raw_message ~= "" then
            segs = { { type = "text", data = { text = tostring(ev.raw_message) } } }
        end
        if #segs > 0 then
            if attach_hdr then
                table.insert(segs, 1, { type = "text", data = { text = src_tag .. "\n" } })
            end
            items[#items + 1] = { segments = segs }
        end
    end
    return items
end

-- --------------------------------------------------------------------
-- 投递：按目标群 merge_forward，带图失败先降级纯文本合并转发
-- --------------------------------------------------------------------
local function bot_identity()
    local info = jn.onebot11.get_login_info()
    local uin = info and info.user_id or 0
    local nick = info and info.nickname or ""
    if not nick or nick == "" then nick = "Bot" end
    return tonumber(uin) or 0, tostring(nick)
end

local function strip_images_from_nodes(nodes)
    local out, removed = {}, false
    for _, n in ipairs(nodes or {}) do
        if type(n.content) == "table" then
            local kept = {}
            for _, seg in ipairs(n.content) do
                if type(seg) == "table" and seg.type == "image" then
                    removed = true
                else
                    kept[#kept + 1] = seg
                end
            end
            if #kept > 0 then
                out[#out + 1] = { user_id = n.user_id, nickname = n.nickname, content = kept }
            end
        elseif n.content ~= nil and n.content ~= "" then
            out[#out + 1] = { user_id = n.user_id, nickname = n.nickname, content = n.content }
        end
    end
    return out, removed
end

local function is_timeout_err(err)
    return tostring(err or ""):lower():find("timeout", 1, true) ~= nil
end

local function deliver_bucket(target_gid, bucket)
    local items = bucket and bucket.items or {}
    if #items == 0 then return end

    local fmin = math.max(1, cfg_num("forward_min_count", 1))
    local want_forward = cfg_bool("merge_forward", true)
        and #items >= fmin
        and jn.onebot11.send_group_forward_msg_sync ~= nil

    if want_forward then
        local uin, nick = bot_identity()
        local custom = cfg_string("forward_sender_name", "")
        if custom ~= "" then nick = custom end
        local nodes = {}
        for _, it in ipairs(items) do
            nodes[#nodes + 1] = {
                user_id = tonumber(it.user_id) or uin,
                nickname = (it.nickname and it.nickname ~= "" and it.nickname) or nick,
                content = it.segments,
            }
        end
        local _, ferr = jn.onebot11.send_group_forward_msg_sync(target_gid, nodes)
        if ferr == nil then
            jn.log.info(string.format("[%s] 已向群 %s 合并转发 %d 条节点", PLUGIN_NAME, tostring(target_gid), #nodes))
            return
        end
        local text_nodes, removed = strip_images_from_nodes(nodes)
        if removed and #text_nodes > 0 then
            local _, ferr2 = jn.onebot11.send_group_forward_msg_sync(target_gid, text_nodes)
            if ferr2 == nil then
                jn.log.warn(string.format("[%s] 群 %s 带图转发失败(%s)，已降级纯文本合并转发", PLUGIN_NAME, tostring(target_gid), tostring(ferr)))
                return
            end
            if is_timeout_err(ferr2) then
                jn.log.warn(string.format("[%s] 群 %s 纯文本合并转发回包超时，按已投递处理以防重复", PLUGIN_NAME, tostring(target_gid)))
                return
            end
            ferr = ferr2
        elseif is_timeout_err(ferr) then
            jn.log.warn(string.format("[%s] 群 %s 合并转发回包超时，按已投递处理以防重复", PLUGIN_NAME, tostring(target_gid)))
            return
        end
        jn.log.warn(string.format("[%s] 群 %s 合并转发失败，退回普通逐条发送: %s", PLUGIN_NAME, tostring(target_gid), tostring(ferr)))
    end

    for _, it in ipairs(items) do
        jn.onebot11.send_group_msg(target_gid, it.segments)
    end
end

-- --------------------------------------------------------------------
-- 按目标群攒批缓冲：支持 sliding（叠加防抖，默认）与 fixed（同时固定延时）
-- --------------------------------------------------------------------
local BUF = {}
local buf_seq = 0

local function flush_bucket(gid_key)
    local b = BUF[gid_key]
    if not b then return end
    BUF[gid_key] = nil
    deliver_bucket(b.target_gid, b)
end

function on_timer_response(req_id, ctx, result, err)
    if type(ctx) ~= "table" or ctx.action ~= "relay_flush" then return end
    local b = BUF[ctx.key]
    if b and b.seq == ctx.seq then
        flush_bucket(ctx.key)
    end
end

local function enqueue_for_target(target_gid, items)
    if #items == 0 then return end
    local key = tostring(target_gid)
    local b = BUF[key]
    if not b then
        b = { target_gid = target_gid, items = {}, seq = 0, has_timer = false }
        BUF[key] = b
    end
    for _, it in ipairs(items) do
        b.items[#b.items + 1] = it
    end

    local window = cfg_num("relay_window", 60)
    local batch_max = math.max(0, cfg_num("batch_max_count", 20))
    if window <= 0 then
        flush_bucket(key)
        return
    end
    if batch_max > 0 and #b.items >= batch_max then
        flush_bucket(key)
        return
    end

    local delay_mode = trim(cfg_string("delay_mode", "sliding")):lower()
    if jn.timer and jn.timer.after then
        if delay_mode == "fixed" then
            -- 固定窗口：仅首条设一次定时器，后续并入同批不再延后
            if not b.has_timer then
                buf_seq = buf_seq + 1
                b.seq = buf_seq
                b.has_timer = true
                jn.timer.after(window, { action = "relay_flush", key = key, seq = b.seq })
            end
        else
            -- 叠加防抖（默认）：每次有新内容都重置 60s 倒计时
            buf_seq = buf_seq + 1
            b.seq = buf_seq
            b.has_timer = true
            jn.timer.after(window, { action = "relay_flush", key = key, seq = b.seq })
        end
    else
        flush_bucket(key)
    end
end

-- --------------------------------------------------------------------
-- 核心入口：监听其它插件出站消息
-- --------------------------------------------------------------------
function on_outbound_message(ev)
    if type(ev) ~= "table" then return end
    if not cfg_bool("enabled", true) then return end
    if ev.message_type ~= "group" then return end
    -- 双重防环：绝不转发自身发出消息
    if ev.source_plugin == PLUGIN_NAME then return end
    if ev.is_reply and not cfg_bool("allow_reply_messages", true) then
        -- 如果整体禁用了回复型消息，仅允许规则中显式声明 :reply 的规则匹配
        local rules = parse_rules()
        local any_explicit_reply = false
        for _, r in ipairs(rules) do
            if tostring(ev.group_id or "") == r.src or r.src == "*" then
                for _, m in ipairs(r.matchers) do
                    if m.mode == "reply" and (m.plugin == "*" or m.plugin == tostring(ev.source_plugin or ""):lower()) then
                        any_explicit_reply = true
                        break
                    end
                end
            end
        end
        if not any_explicit_reply then return end
    end

    local rules = parse_rules()
    if #rules == 0 then return end

    local src_gid = tonumber(ev.group_id) or 0
    local target_set, targets = {}, {}
    for _, r in ipairs(rules) do
        if rule_matches(ev, r) then
            for _, dst in ipairs(r.targets) do
                if dst ~= src_gid and not target_set[dst] then
                    target_set[dst] = true
                    targets[#targets + 1] = dst
                end
            end
        end
    end
    if #targets == 0 then return end

    local items = build_items_from_event(ev)
    if #items == 0 then return end

    local sig = extract_content_signature(ev)
    local dedup_ttl = math.max(0, cfg_num("dedup_ttl", 600))

    for _, dst in ipairs(targets) do
        local dup = false
        if dedup_ttl > 0 and sig ~= "" and jn.cache and jn.cache.get then
            local dk = "relay_dup:" .. tostring(dst) .. ":" .. sig
            if jn.cache.get(dk) then
                dup = true
            else
                jn.cache.set(dk, "1", dedup_ttl)
            end
        end
        if not dup then
            enqueue_for_target(dst, items)
        end
    end
end

-- --------------------------------------------------------------------
-- 管理命令：/relay status | /relay flush
-- --------------------------------------------------------------------
local function is_admin(event)
    local uid = tostring(event and event.user_id or "")
    for _, a in ipairs((event and event.admins) or {}) do
        if tostring(a) == uid then return true end
    end
    return false
end

jn.command.register("relay status", function(args, event)
    if not is_admin(event) then return true, "仅管理员可查看转发队列状态" end
    local rules = parse_rules()
    local queued_lines = {}
    for k, b in pairs(BUF) do
        queued_lines[#queued_lines + 1] = string.format("群 %s: %d 条待发", k, #b.items)
    end
    table.sort(queued_lines)
    local qtext = (#queued_lines > 0) and table.concat(queued_lines, "；") or "暂无堆积"
    return true, string.format("group-relay 已加载 %d 条路由规则 | 窗口=%ss 模式=%s | 队列：%s",
        #rules, cfg_string("relay_window", "60"), cfg_string("delay_mode", "sliding"), qtext)
end, { description = "查看跨群转发状态", usage = "/relay status" })

jn.command.register("relay flush", function(args, event)
    if not is_admin(event) then return true, "仅管理员可手动刷出队列" end
    local keys = {}
    for k in pairs(BUF) do keys[#keys + 1] = k end
    for _, k in ipairs(keys) do flush_bucket(k) end
    return true, "已立即发送 " .. #keys .. " 个目标群的待转发队列"
end, { description = "立即发送所有待转发队列", usage = "/relay flush" })
