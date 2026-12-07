-- ====================================================================
-- group-relay 跨群插件出站消息合并转发插件
-- --------------------------------------------------------------------
-- 依赖主程序 PluginEngine 的 on_outbound_message(ev) 钩子：
--   仅捕获由其它插件成功发出的出站消息（不捕获 Agent 闲聊/人工发言）。
--   按「目标群 dst_group_id」建桶攒批，默认 3600s (1 小时) 固定窗口（fixed），
--   窗口期间通过 group_recall 与 get_msg 自动剔除被撤回消息，到期统一合并转发。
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

-- --------------------------------------------------------------------
-- 撤回追踪（bot_msg_id + trigger_msg_id 双 ID 锚定）
-- --------------------------------------------------------------------
local RECALLED_IDS = {}

local function norm_msg_id(v)
    if v == nil then return "" end
    local s
    if type(v) == "number" then
        if v == 0 then return "" end
        s = string.format("%.0f", v)
    else
        s = trim(v)
    end
    if s == "" or s == "0" then return "" end
    return s
end

local function prune_recalled_ids(now)
    local ttl = math.max(3600, cfg_num("hold_window", 0) + cfg_num("relay_window", 3600) + 600)
    for k, ts in pairs(RECALLED_IDS) do
        if (now - ts) > ttl then
            RECALLED_IDS[k] = nil
        end
    end
end

local function mark_recalled(mid)
    local id = norm_msg_id(mid)
    if id == "" then return end
    local now = os.time()
    RECALLED_IDS[id] = now
    prune_recalled_ids(now)
    if jn.cache and jn.cache.set then
        local ttl = math.max(3600, cfg_num("hold_window", 0) + cfg_num("relay_window", 3600) + 600)
        jn.cache.set("relay_recall:" .. id, "1", ttl)
    end
end

local function is_recalled_id(mid)
    local id = norm_msg_id(mid)
    if id == "" then return false end
    if RECALLED_IDS[id] ~= nil then return true end
    if jn.cache and jn.cache.get and jn.cache.get("relay_recall:" .. id) then
        RECALLED_IDS[id] = os.time()
        return true
    end
    return false
end

local function item_matches_msg_id(it, target_id)
    if not it or target_id == "" then return false end
    return (it.bot_msg_id == target_id) or (it.trigger_msg_id == target_id)
end

local function is_timeout_err(err)
    return tostring(err or ""):lower():find("timeout", 1, true) ~= nil
end

local function is_transient_rpc_err(err)
    local low = tostring(err or ""):lower()
    return low:find("timeout", 1, true) ~= nil
        or low:find("eof", 1, true) ~= nil
        or low:find("connection", 1, true) ~= nil
        or low:find("broken pipe", 1, true) ~= nil
        or low:find("refused", 1, true) ~= nil
end

local function release_dedup_key(dk)
    if dk and dk ~= "" and jn.cache and jn.cache.del then
        jn.cache.del(dk)
    end
end

local function copy_item_with_ids(it, bot_msg_id, trigger_msg_id, dedup_key, ready_at)
    return {
        user_id = it.user_id,
        nickname = it.nickname,
        segments = it.segments,
        bot_msg_id = bot_msg_id,
        trigger_msg_id = trigger_msg_id,
        dedup_key = dedup_key,
        ready_at = tonumber(ready_at) or 0,
    }
end

local function filter_valid_items(items)
    local block_recall = cfg_bool("block_recalled", true)
    local verify_msg = cfg_bool("verify_before_send", true)
        and jn.onebot11 ~= nil and jn.onebot11.get_msg ~= nil
    if not block_recall and not verify_msg then
        return items
    end
    local kept, checked = {}, {}
    local function is_id_missing(id)
        if id == "" then return false end
        if block_recall and is_recalled_id(id) then return true end
        if verify_msg then
            if checked[id] ~= nil then return checked[id] end
            local info, err = jn.onebot11.get_msg(id)
            local missing = (info == nil) and (err ~= nil) and (not is_transient_rpc_err(err))
            checked[id] = missing
            if missing then
                mark_recalled(id)
                return true
            end
        end
        return false
    end

    for _, it in ipairs(items or {}) do
        if is_id_missing(norm_msg_id(it.bot_msg_id)) or is_id_missing(norm_msg_id(it.trigger_msg_id)) then
            release_dedup_key(it.dedup_key)
            jn.log.info(string.format("[%s] 拦截已撤回/失效消息，移出转发队列 (bot_msg=%s trigger_msg=%s)",
                PLUGIN_NAME, tostring(it.bot_msg_id or ""), tostring(it.trigger_msg_id or "")))
        else
            kept[#kept + 1] = it
        end
    end
    return kept
end

local LAST_SENT_AT = {}

local function deliver_bucket(target_gid, bucket)
    local raw_items = bucket and bucket.items or {}
    if #raw_items == 0 then return false end

    local items = filter_valid_items(raw_items)
    if #items == 0 then return false end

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
            return true
        end
        local text_nodes, removed = strip_images_from_nodes(nodes)
        if removed and #text_nodes > 0 then
            local _, ferr2 = jn.onebot11.send_group_forward_msg_sync(target_gid, text_nodes)
            if ferr2 == nil then
                jn.log.warn(string.format("[%s] 群 %s 带图转发失败(%s)，已降级纯文本合并转发", PLUGIN_NAME, tostring(target_gid), tostring(ferr)))
                return true
            end
            if is_timeout_err(ferr2) then
                jn.log.warn(string.format("[%s] 群 %s 纯文本合并转发回包超时，按已投递处理以防重复", PLUGIN_NAME, tostring(target_gid)))
                return true
            end
            ferr = ferr2
        elseif is_timeout_err(ferr) then
            jn.log.warn(string.format("[%s] 群 %s 合并转发回包超时，按已投递处理以防重复", PLUGIN_NAME, tostring(target_gid)))
            return true
        end
        jn.log.warn(string.format("[%s] 群 %s 合并转发失败，退回普通逐条发送: %s", PLUGIN_NAME, tostring(target_gid), tostring(ferr)))
    end

    for _, it in ipairs(items) do
        jn.onebot11.send_group_msg(target_gid, it.segments)
    end
    return true
end

-- --------------------------------------------------------------------
-- 统一目标群攒批桶（BUF）：
--   relay_window（默认 3600s = 1 小时）+ delay_mode（默认 fixed）：
--     同目标群在 1 小时窗口内收到的消息进入同一队列攒批，到期统一合并转发；
--   hold_window（默认 0s，可选防秒撤回冷静期）：
--     不再单独延后拆分队列，仅在同桶内标记单条最早可发时间 ready_at；
--     窗口期间收到 group_recall 或发送前 get_msg 核验失败会自动剔除该条。
-- --------------------------------------------------------------------
local BUF = {}
local buf_seq = 0

local function earliest_ready_at(items)
    local min_ts = nil
    for _, it in ipairs(items or {}) do
        local ts = tonumber(it.ready_at) or 0
        if min_ts == nil or ts < min_ts then
            min_ts = ts
        end
    end
    return min_ts or 0
end

local function in_bucket_has_dedup(target_gid, dk)
    if not dk or dk == "" then return false end
    local b = BUF[tostring(target_gid)]
    if not b then return false end
    for _, it in ipairs(b.items or {}) do
        if it.dedup_key == dk then
            return true
        end
    end
    return false
end

local flush_bucket

local function schedule_bucket_timer(key, b, wait_sec, force_reset)
    if not (jn.timer and jn.timer.after) then
        flush_bucket(key, true)
        return
    end
    if force_reset or not b.has_timer then
        local w = math.max(0.01, tonumber(wait_sec) or 0.01)
        buf_seq = buf_seq + 1
        b.seq = buf_seq
        b.has_timer = true
        b.flush_at = os.time() + math.ceil(w)
        jn.timer.after(w, { action = "relay_flush", key = key, seq = b.seq })
    end
end

flush_bucket = function(gid_key, ignore_hold)
    local b = BUF[gid_key]
    if not b then return end
    BUF[gid_key] = nil

    local now = os.time()
    local ready, pending = {}, {}
    for _, it in ipairs(b.items or {}) do
        if ignore_hold or (tonumber(it.ready_at) or 0) <= now then
            ready[#ready + 1] = it
        else
            pending[#pending + 1] = it
        end
    end

    local sent = false
    if #ready > 0 then
        if deliver_bucket(b.target_gid, { target_gid = b.target_gid, items = ready }) then
            LAST_SENT_AT[gid_key] = os.time()
            sent = true
        end
    end

    if #pending > 0 then
        local nb = {
            target_gid = b.target_gid,
            items = pending,
            seq = 0,
            has_timer = false,
            flush_at = 0,
        }
        BUF[gid_key] = nb
        local earliest = earliest_ready_at(pending)
        local min_wait = math.max(1, earliest - os.time())
        local window = math.max(0, cfg_num("relay_window", 3600))
        local wait_sec = sent and math.max(window, min_wait) or min_wait
        schedule_bucket_timer(gid_key, nb, wait_sec, true)
    end
end

local function enqueue_send_bucket(target_gid, items)
    if #items == 0 then return end
    local key = tostring(target_gid)
    local b = BUF[key]
    if not b then
        b = { target_gid = target_gid, items = {}, seq = 0, has_timer = false, flush_at = 0 }
        BUF[key] = b
    end
    for _, it in ipairs(items) do
        b.items[#b.items + 1] = it
    end

    local now = os.time()
    local window = math.max(0, cfg_num("relay_window", 3600))
    local batch_max = math.max(0, cfg_num("batch_max_count", 20))
    if window <= 0 then
        local earliest = earliest_ready_at(b.items)
        if earliest <= now then
            flush_bucket(key, false)
        else
            schedule_bucket_timer(key, b, earliest - now, false)
        end
        return
    end

    local elapsed = now - (LAST_SENT_AT[key] or 0)
    local cooldown_left = math.max(0, window - elapsed)

    if batch_max > 0 and #b.items >= batch_max then
        if cooldown_left <= 0 then
            flush_bucket(key, false)
        else
            schedule_bucket_timer(key, b, cooldown_left, true)
        end
        return
    end

    local delay_mode = trim(cfg_string("delay_mode", "fixed")):lower()
    local wait_sec = math.max(window, cooldown_left)
    if delay_mode == "sliding" then
        schedule_bucket_timer(key, b, wait_sec, true)
    else
        schedule_bucket_timer(key, b, wait_sec, false)
    end
end

local function remove_recalled_from_queues(mid)
    local id = norm_msg_id(mid)
    if id == "" then return 0 end
    local removed_cnt = 0

    for k, b in pairs(BUF) do
        local kept = {}
        for _, it in ipairs(b.items or {}) do
            if item_matches_msg_id(it, id) then
                release_dedup_key(it.dedup_key)
                removed_cnt = removed_cnt + 1
            else
                kept[#kept + 1] = it
            end
        end
        if #kept == 0 then
            BUF[k] = nil
        else
            b.items = kept
        end
    end

    if removed_cnt > 0 then
        jn.log.info(string.format("[%s] 检测到撤回消息 msg_id=%s，已从转发队列移除 %d 条记录",
            PLUGIN_NAME, id, removed_cnt))
    end
    return removed_cnt
end

function on_timer_response(req_id, ctx, result, err)
    if type(ctx) ~= "table" then return end
    if ctx.action == "relay_flush" then
        local b = BUF[ctx.key]
        if b and b.seq == ctx.seq then
            flush_bucket(ctx.key, false)
        end
    end
end

local function enqueue_for_target(target_gid, items, bot_msg_id, trigger_msg_id, dedup_key)
    if #items == 0 then return end
    if cfg_bool("block_recalled", true) and (is_recalled_id(bot_msg_id) or is_recalled_id(trigger_msg_id)) then
        release_dedup_key(dedup_key)
        return
    end
    local hold_sec = math.max(0, cfg_num("hold_window", 0))
    local ready_at = os.time() + hold_sec
    local stamped = {}
    for _, it in ipairs(items) do
        stamped[#stamped + 1] = copy_item_with_ids(it, bot_msg_id, trigger_msg_id, dedup_key, ready_at)
    end

    enqueue_send_bucket(target_gid, stamped)
end

-- --------------------------------------------------------------------
-- 撤回监听：收到 group_recall 立即清理观察/待发队列，不消费事件
-- --------------------------------------------------------------------
function on_notice(event)
    if type(event) ~= "table" or event.notice_type ~= "group_recall" then
        return false
    end
    if not cfg_bool("block_recalled", true) then
        return false
    end
    local mid = norm_msg_id(event.message_id)
    if mid ~= "" then
        mark_recalled(mid)
        remove_recalled_from_queues(mid)
    end
    return false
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

    local bot_msg_id = norm_msg_id(ev.message_id)
    local trigger_msg_id = norm_msg_id(ev.reply_to)
    if cfg_bool("block_recalled", true) and (is_recalled_id(bot_msg_id) or is_recalled_id(trigger_msg_id)) then
        return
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
        local dk = nil
        if dedup_ttl > 0 and sig ~= "" then
            dk = "relay_dup:" .. tostring(dst) .. ":" .. sig
            if in_bucket_has_dedup(dst, dk) then
                dup = true
            elseif jn.cache and jn.cache.get then
                if jn.cache.get(dk) then
                    dup = true
                else
                    jn.cache.set(dk, "1", dedup_ttl)
                end
            end
        end
        if not dup then
            enqueue_for_target(dst, items, bot_msg_id, trigger_msg_id, dk)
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
    local now = os.time()
    local queued_lines = {}
    for k, b in pairs(BUF) do
        local left = (b.flush_at and b.flush_at > now) and (b.flush_at - now) or 0
        queued_lines[#queued_lines + 1] = string.format("群 %s: %d 条待发(约 %ds 后发送)", k, #(b.items or {}), left)
    end
    table.sort(queued_lines)
    local qtext = (#queued_lines > 0) and table.concat(queued_lines, "；") or "暂无堆积"
    return true, string.format("group-relay 已加载 %d 条路由规则 | 攒批窗口=%ss(%s) 最低防撤回=%ss | 待发队列：%s",
        #rules, cfg_string("relay_window", "3600"), cfg_string("delay_mode", "fixed"), cfg_string("hold_window", "0"), qtext)
end, { description = "查看跨群转发状态", usage = "/relay status" })

jn.command.register("relay flush", function(args, event)
    if not is_admin(event) then return true, "仅管理员可手动刷出队列" end
    local keys = {}
    for k in pairs(BUF) do keys[#keys + 1] = k end
    for _, k in ipairs(keys) do flush_bucket(k, true) end
    return true, "已立即发送 " .. #keys .. " 个目标群的待转发队列"
end, { description = "立即发送所有待转发队列", usage = "/relay flush" })
