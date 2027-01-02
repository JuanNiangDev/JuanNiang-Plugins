-- ai_reset_monitor — 纯后台配置，按订阅抓取信源并分群播报。

local jn = require("jn")

---@diagnostic disable: undefined-global

local function load_module(filename, ...)
    local src, err = jn.file.read(filename)
    if not src then
        jn.log.error("[ai_reset_monitor] 读取模块失败 " .. filename .. ": " .. tostring(err))
        return nil
    end
    local chunk, lerr = loadstring(src, filename)
    if not chunk then
        jn.log.error("[ai_reset_monitor] 解析模块语法失败 " .. filename .. ": " .. tostring(lerr))
        return nil
    end
    local ok, factory = pcall(chunk)
    if not ok or type(factory) ~= "function" then
        jn.log.error("[ai_reset_monitor] 模块未返回工厂函数 " .. filename)
        return nil
    end
    local ok2, mod = pcall(factory, ...)
    if not ok2 or type(mod) ~= "table" then
        jn.log.error("[ai_reset_monitor] 模块初始化失败 " .. filename .. ": " .. tostring(mod))
        return nil
    end
    return mod
end

local common = load_module("common.lua", jn)
local store = load_module("store.lua", jn, common)
local sources = load_module("sources.lua", jn, common)
local llm_mod = load_module("llm.lua", jn, common)
local watcher = load_module("watcher.lua", jn, common, sources, store)

local state = {
    running = false,
    started_at = 0,
    last_poll_ts = 0,
    last_status_poll_ts = 0,
    last_x_poll_ts = 0,
    active_status_incident = false,
    pending_x_trigger = false,
    manual_done = false,
    was_quiet = false,
    batches = {},
    next_batch_id = 1,
    llm_pending = {},
    llm_queue = {},
    llm_inflight = false,
    llm_last_ts = 0,
    llm_pump_scheduled = false,
    restore_provider_id = nil,
    send_queue = {},
    send_timer_active = false,
}

-- --------------------------------------------------------------------
-- 串行节流发送队列（间隔 1.5s，避免并发突发触发协议端风控；支持群聊与 private:<qq> 测试）
-- --------------------------------------------------------------------
local function enqueue_send(target_id, text, is_private)
    if not target_id or target_id <= 0 or not text or text == "" then return end
    state.send_queue[#state.send_queue + 1] = { target_id = target_id, is_private = (is_private == true), text = text }
    if not state.send_timer_active and jn.timer and jn.timer.after then
        state.send_timer_active = true
        jn.timer.after(0.2, { action = "send_pump" })
    elseif not (jn.timer and jn.timer.after) then
        if is_private and jn.onebot11 and jn.onebot11.send_private_msg then
            jn.onebot11.send_private_msg(target_id, text)
        elseif not is_private and jn.onebot11 and jn.onebot11.send_group_msg then
            jn.onebot11.send_group_msg(target_id, text)
        end
    end
end

local function pump_send_queue()
    if #state.send_queue == 0 then
        state.send_timer_active = false
        return
    end
    local item = table.remove(state.send_queue, 1)
    if item and jn.onebot11 then
        local ok, err
        if item.is_private and jn.onebot11.send_private_msg then
            ok, err = jn.onebot11.send_private_msg(item.target_id, item.text)
        elseif not item.is_private and jn.onebot11.send_group_msg then
            ok, err = jn.onebot11.send_group_msg(item.target_id, item.text)
        end
        if not ok then
            jn.log.warn(string.format("[%s] 目标 %s:%s 发送失败: %s",
                common.PLUGIN_NAME, item.is_private and "private" or "group", tostring(item.target_id), tostring(err)))
        end
    end
    if #state.send_queue > 0 and jn.timer and jn.timer.after then
        jn.timer.after(1.5, { action = "send_pump" })
    else
        state.send_timer_active = false
    end
end

-- --------------------------------------------------------------------
-- 事件类型过滤与静默队列冲刷
-- --------------------------------------------------------------------
local function enabled_event_kinds()
    local raw = common.cfg_list("notify_event_kinds")
    if #raw == 0 then
        return {
            direct_reset = true, banked_reset = true,
            scheduled_reset = true, rule_change = true,
            status_incident = true, status_resolved = true,
        }
    end
    local set = { status_incident = true, status_resolved = true }
    for _, v in ipairs(raw) do
        set[v:lower()] = true
    end
    return set
end

local function flush_pending_queues()
    if common.is_in_quiet_hours() then return end
    local gids = store.list_pending_groups()
    for _, gid in ipairs(gids) do
        local rows = store.take_pending_for_group(gid)
        if #rows > 0 then
            local blocks = { "☀️ 夜间静默期间收到的 AI 重置/状态提醒汇总：" .. common.WATERMARK }
            local ids = {}
            for _, r in ipairs(rows) do
                ids[#ids + 1] = r.id
                blocks[#blocks + 1] = "────────\n" .. common.strip_wm(tostring(r.message_text or ""))
            end
            -- 单条过大时按每 3 条拆段
            local chunk_size = 3
            if #rows <= chunk_size then
                enqueue_send(gid, table.concat(blocks, "\n"))
            else
                enqueue_send(gid, blocks[1])
                for i = 2, #blocks, chunk_size do
                    local slice = {}
                    for j = i, math.min(#blocks, i + chunk_size - 1) do
                        slice[#slice + 1] = blocks[j]
                    end
                    enqueue_send(gid, table.concat(slice, "\n"))
                end
            end
            store.delete_pending_ids(ids)
            jn.log.info(string.format("[%s] 已向群 %s 补发夜间静默消息 %d 条",
                common.PLUGIN_NAME, tostring(gid), #rows))
        end
    end
end

-- --------------------------------------------------------------------
-- 批处理收尾与分群发送
-- --------------------------------------------------------------------
local function build_diagnostic_summary(batch)
    local lines = {
        "🩺 AI 重置与服务状态监控 — 手动诊断汇总" .. common.WATERMARK,
        "🕒 检测时间：" .. common.format_cst(os.time()),
        string.format("📡 信源统计：总计 %d 个（成功 %d / 失败 %d）",
            batch.total_sources, batch.ok_sources, batch.fail_sources),
        string.format("候选 %d 条，重复 %d 条", batch.candidate_count, batch.duplicate_count),
    }
    table.sort(batch.diagnostics)
    for _, line in ipairs(batch.diagnostics) do lines[#lines + 1] = line end
    if #batch.errors > 0 then
        lines[#lines + 1] = "⚠️ 异常信源：" .. common.clip(table.concat(batch.errors, "；"), 300)
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "📋 各产品最新记录："

    local by_prod = {}
    -- 先填数据库最近已知记录，再用本次抓到的最新记录覆盖
    for _, row in ipairs(store.latest_per_product()) do
        by_prod[row.product] = {
            product = row.product,
            title = row.title,
            event_kind = row.event_kind,
            ts = tonumber(row.announced_ts) or 0,
            url = row.source_url,
        }
    end
    for _, cand in pairs(batch.latest_by_prod) do
        local cur = by_prod[cand.product]
        if not cur or (cand.announced_ts or 0) >= (cur.ts or 0) then
            by_prod[cand.product] = {
                product = cand.product,
                title = cand.title,
                event_kind = cand.event_kind or "",
                ts = cand.announced_ts or 0,
                url = cand.source_url,
            }
        end
    end

    local all_prods = {}
    for _, k in ipairs(common.RESET_PRODUCTS) do all_prods[#all_prods + 1] = k end
    for _, k in ipairs(common.STATUS_PRODUCTS) do all_prods[#all_prods + 1] = k end

    for _, pk in ipairs(all_prods) do
        local label = common.PRODUCT_LABELS[pk] or pk
        local rec = by_prod[pk]
        if rec then
            local ts_str = rec.ts > 0 and common.format_cst(rec.ts) or "未知时间"
            lines[#lines + 1] = string.format("• %s\n  %s | %s",
                label, ts_str, common.clip(rec.title or "", 64))
        else
            lines[#lines + 1] = string.format("• %s：暂无重置/异常信号", label)
        end
    end

    return table.concat(lines, "\n")
end

local function dispatch_event_to_groups(batch, ev)
    local kinds_ok = enabled_event_kinds()
    if not kinds_ok[ev.event_kind] then
        jn.log.info(string.format("[%s] 事件类型未开启，跳过推送: %s (%s)",
            common.PLUGIN_NAME, tostring(ev.product), tostring(ev.event_kind)))
        if not batch.is_manual then store.mark_seen(ev, false) end
        return
    end

    local default_style = common.norm_style(common.cfg_string("summary_style", "both"), "both")

    -- 手动测试 / 回放：仅发送给 test_group（支持 group / private:<qq>）
    if batch.is_manual then
        local gid = batch.manual_target_gid
        if gid and gid > 0 then
            local style = default_style
            if not batch.manual_is_private then
                for _, sub in ipairs(batch.subs) do
                    if sub.group_id == gid then
                        if not sub.products[ev.product] then
                            return
                        end
                        style = sub.style or default_style
                        break
                    end
                end
            end
            enqueue_send(gid, llm_mod.format_alert(ev, style), batch.manual_is_private)
            batch.replayed_count = (batch.replayed_count or 0) + 1
        end
        return
    end

    local quiet = common.is_in_quiet_hours()
    local rendered_cache = {}
    local delivered_any = false

    for _, sub in ipairs(batch.subs) do
        if sub.products[ev.product] then
            local style = sub.style or default_style
            local eff_key = style
            if style == "major_persona" then
                eff_key = ev.is_major and "both" or "objective"
            end
            if not rendered_cache[eff_key] then
                rendered_cache[eff_key] = llm_mod.format_alert(ev, style)
            end
            local msg = rendered_cache[eff_key]
            if quiet then
                store.enqueue_pending(sub.group_id, ev.event_key, ev.product, msg)
                delivered_any = true
            else
                enqueue_send(sub.group_id, msg)
                delivered_any = true
            end
        end
    end

    if not batch.is_manual and (ev.event_kind == "status_incident" or ev.event_kind == "status_resolved") then
        batch.status_triggered_change = true
    end
    store.mark_seen(ev, delivered_any)
    if not batch.is_manual and ev.is_state_probe and ev.probe_key then
        local done_ts = os.time()
        if ev.event_kind == "status_incident" then
            store.set_probe_state(ev.probe_key, {
                product = ev.product,
                current_state = "outage",
                notified_state = "outage",
                episode_id = tostring(ev.episode_id or done_ts),
                episode_started_at = tonumber(ev.episode_started_at) or done_ts,
                last_checked_at = done_ts,
                last_transition_at = done_ts,
            })
        elseif ev.event_kind == "status_resolved" then
            store.set_probe_state(ev.probe_key, {
                product = ev.product,
                current_state = "normal",
                notified_state = "normal",
                episode_id = "",
                episode_started_at = 0,
                last_checked_at = done_ts,
                last_transition_at = done_ts,
            })
        end
    end
end

local start_poll
local submit_candidate_to_llm

local function attach_lookback_context(cand, lookback_sec, now_ts)
    if not cand.product or cand.product == "" then return end
    -- 状态只使用事故自身时间线，禁止把同一服务的其他事件带入摘要。
    if cand.event_kind == "status_incident" or cand.event_kind == "status_resolved" then return end
    local ctx_sec = math.max(lookback_sec, 72 * 3600)
    local until_ts = (cand.announced_ts or 0) > 0 and cand.announced_ts or now_ts
    local recent = store.recent_for_product(cand.product, ctx_sec, until_ts, 5)
    if not recent or #recent == 0 then return end
    local lines = {}
    for _, r in ipairs(recent) do
        if r.event_key ~= cand.event_key then
            local extra = ""
            if type(r.payload_json) == "string" and r.payload_json ~= "" then
                local ok_p, pj = pcall(jn.json.decode, r.payload_json)
                if ok_p and type(pj) == "table" and pj.objective_summary and pj.objective_summary ~= "" then
                    extra = " | " .. common.clip(pj.objective_summary, 120)
                end
            end
            lines[#lines + 1] = string.format("[%s] (%s) %s%s",
                common.format_cst(tonumber(r.announced_ts) or 0),
                tostring(r.event_kind or ""),
                common.clip(tostring(r.title or ""), 60),
                extra)
        end
    end
    if #lines > 0 then
        cand.lookback_label = "此前同产品记录，仅用于核对预告与完成回复"
        cand.lookback_context = table.concat(lines, "\n")
    end
end

local function enqueue_or_verify_candidate(batch, cand, lookback_sec, now_ts)
    -- 状态快照只说明本次观测，不拼接历史摘要。
    if not cand.is_state_probe then
        attach_lookback_context(cand, lookback_sec, now_ts)
    end
    if cand.notice_kind or (cand.needs_status_lookup and cand.status_detail_url) then
        local id = jn.http.get_async(cand.notice_kind and cand.source_url or cand.status_detail_url, {
            proxy = cand.notice_proxy or cand.status_proxy or "",
            headers = {
                ["User-Agent"] = common.UA,
                ["Accept"] = "application/json, text/html, */*;q=0.8",
            },
            ctx = { batch_id = batch.id, stage = "detail", cand = cand, lookback_sec = lookback_sec },
        })
        if id and id ~= 0 then
            batch.pending_http = batch.pending_http + 1
            return
        end
    end
    submit_candidate_to_llm(batch, cand)
end

local function finish_batch_if_ready(batch)
    if not batch or batch.finished then return end
    if batch.pending_http > 0 or batch.pending_llm > 0 then return end

    batch.finished = true
    state.batches[batch.id] = nil
    state.running = false

    if batch.inbox_key then store.finish_received(batch.inbox_key) end
    if batch.inbox_key or common.cfg_string("watcher_url", "") ~= "" then watcher.wake() end

    if batch.is_manual then
        local gid = batch.manual_target_gid
        if gid and gid > 0 then
            if batch.replay_hours > 0 then
                local summary = string.format(
                    "🧪 手动回放测试完成（最近 %d 小时）：信源 %d/%d，共命中并推送 %d 条提醒。",
                    batch.replay_hours, batch.ok_sources, batch.total_sources, batch.replayed_count or 0
                ) .. common.WATERMARK
                enqueue_send(gid, summary, batch.manual_is_private)
                jn.log.info(string.format("[%s] 手动回放测试完成 target=%s:%d replayed=%d",
                    common.PLUGIN_NAME, batch.manual_is_private and "private" or "group", gid, batch.replayed_count or 0))
            else
                enqueue_send(gid, build_diagnostic_summary(batch), batch.manual_is_private)
            end
        else
            jn.log.warn("[" .. common.PLUGIN_NAME .. "] manual_trigger 完成，但未配置 test_group 或 group_subscriptions")
        end
    else
        for _, cand in ipairs(batch.baseline_marks) do
            if cand._probe_baseline and cand.probe_key then
                store.set_probe_state(cand.probe_key, cand)
            else
                store.mark_seen(cand, false)
            end
        end
        for _, cand in ipairs(batch.suppressed_marks or {}) do
            store.mark_seen(cand, false)
        end
        for _, src_key in ipairs(batch.seed_marks) do
            store.mark_seen({ event_key = src_key, product = "_meta", event_kind = "seed", title = src_key }, false)
        end
        if not common.is_in_quiet_hours() then
            flush_pending_queues()
        end
        state.active_status_incident = store.has_open_status_incident(os.time())
        if batch.scope == "status" and batch.status_triggered_change
            and common.cfg_bool("status_trigger_x", true) then
            jn.log.info("[" .. common.PLUGIN_NAME .. "] 状态页检出异常/恢复变化，联动触发抓一次 X 与聚合源...")
            start_poll(false, "x", "status_trigger")
        elseif state.pending_x_trigger then
            state.pending_x_trigger = false
            start_poll(false, "x", "pending_trigger")
        end
    end

    jn.log.info(string.format("[%s] 轮询完成 (scope=%s, manual=%s, 源=%d/%d, 候选=%d, LLM校验=%d)",
        common.PLUGIN_NAME, tostring(batch.scope or "all"), tostring(batch.is_manual),
        batch.ok_sources, batch.total_sources, batch.candidate_count, batch.llm_count))
end

-- --------------------------------------------------------------------
-- 串行节流 LLM 队列（单并发 + 退避重试 + 自动切备选模型，完成后还原主模型）
-- --------------------------------------------------------------------
local function restore_provider_if_needed()
    if state.restore_provider_id and jn.agent and jn.agent.switch_provider then
        local ok, err = pcall(jn.agent.switch_provider, state.restore_provider_id)
        if not ok then
            jn.log.warn("[" .. common.PLUGIN_NAME .. "] 还原主模型失败: " .. tostring(err))
        else
            jn.log.info("[" .. common.PLUGIN_NAME .. "] 已还原主文本模型")
        end
        state.restore_provider_id = nil
    end
end

local function switch_temp_provider(target_query, reason)
    local q = common.trim(target_query)
    if q == "" or not (jn.agent and jn.agent.switch_provider) then return false end
    local target, active = llm_mod.match_text_provider(q)
    if not target then
        jn.log.warn(string.format("[%s] 未找到匹配的文本模型 %q", common.PLUGIN_NAME, q))
        return false
    end
    local tid = tostring(target.ID or target.id or "")
    local aid = active and tostring(active.ID or active.id or "") or ""
    if tid == "" or tid == aid then return false end
    if not state.restore_provider_id and aid ~= "" then
        state.restore_provider_id = aid
    end
    local ok, err = pcall(jn.agent.switch_provider, tid)
    if ok then
        local label = tostring(target.Name or target.name or target.Model or target.model or tid)
        jn.log.info(string.format("[%s] 临时切换文本模型至 %s（%s）", common.PLUGIN_NAME, label, tostring(reason)))
        return true
    end
    jn.log.warn(string.format("[%s] 切换文本模型失败 %s: %s", common.PLUGIN_NAME, tid, tostring(err)))
    return false
end

local function schedule_llm_pump(delay, waited)
    if state.llm_pump_scheduled then return end
    if jn.timer and jn.timer.after then
        state.llm_pump_scheduled = true
        jn.timer.after(math.max(0.1, delay or 0.1), { action = "llm_pump", waited = waited == true })
    end
end

local function is_transient_llm_err(err)
    local s = tostring(err or ""):lower()
    return s:find("503", 1, true) ~= nil
        or s:find("429", 1, true) ~= nil
        or s:find("no_healthy_account", 1, true) ~= nil
        or s:find("unavailable", 1, true) ~= nil
        or s:find("timeout", 1, true) ~= nil
        or s:find("rate", 1, true) ~= nil
end

local function finalize_llm_fallback(batch, cand)
    if batch.inbox_key then return end -- 等待下一次重试，不能把调用失败记作无关
    local fb = llm_mod.deterministic_fallback(cand)
    if fb.is_relevant then
        cand.product = fb.product
        cand.event_kind = fb.event_kind
        cand.is_major = fb.is_major
        cand.title = fb.title
        cand.scope = fb.scope
        cand.objective_summary = fb.objective_summary
        cand.persona_comment = fb.persona_comment
        dispatch_event_to_groups(batch, cand)
    else
        if not batch.is_manual then
            cand.event_kind = "unrelated"
            store.mark_seen(cand, false)
        end
    end
end

local function pump_llm_queue(waited)
    if state.llm_inflight then return end
    while #state.llm_queue > 0 and state.llm_queue[1].batch.finished do
        table.remove(state.llm_queue, 1)
    end
    if #state.llm_queue == 0 then
        restore_provider_if_needed()
        return
    end

    local min_gap = math.max(0.2, common.cfg_num("llm_min_interval", 1.5))
    local now = os.time()
    local elapsed = now - state.llm_last_ts
    if not waited and state.llm_last_ts > 0 and elapsed < min_gap and jn.timer and jn.timer.after then
        schedule_llm_pump(min_gap - elapsed, true)
        return
    end

    -- 如配置了首选模型，在队列启动时切换到首选模型
    local pref = common.cfg_string("text_provider_id", "")
    if pref ~= "" and not state.used_fallback_provider then
        switch_temp_provider(pref, "插件指定模型")
    end

    local task = table.remove(state.llm_queue, 1)
    local batch = task.batch
    local cand = task.cand

    local messages = llm_mod.build_messages(cand, batch.need_persona)
    local timeout = math.max(15, common.cfg_num("llm_timeout", 60))
    state.llm_inflight = true
    state.llm_last_ts = os.time()
    local req_id, err = jn.llm.chat_async(messages, { timeout = timeout })
    if not req_id or req_id == 0 then
        state.llm_inflight = false
        jn.log.warn(string.format("[%s] 提交 LLM 失败: %s", common.PLUGIN_NAME, tostring(err)))
        batch.pending_llm = math.max(0, batch.pending_llm - 1)
        finalize_llm_fallback(batch, cand)
        finish_batch_if_ready(batch)
        schedule_llm_pump(min_gap)
        return
    end
    state.llm_pending[req_id] = task
end

submit_candidate_to_llm = function(batch, cand)
    if cand.is_state_probe and batch.is_manual then
        return
    end

    if cand.localized and not batch.need_persona then
        finalize_llm_fallback(batch, cand)
        return
    end

    if not jn.llm or not jn.llm.available or not jn.llm.available() or not jn.llm.chat_async then
        finalize_llm_fallback(batch, cand)
        return
    end

    batch.pending_llm = batch.pending_llm + 1
    batch.llm_count = batch.llm_count + 1
    state.llm_queue[#state.llm_queue + 1] = { batch = batch, cand = cand, attempt = 0 }
    if jn.timer and jn.timer.after then
        schedule_llm_pump(0.1)
    else
        pump_llm_queue()
    end
end

local function prepare_state_probe_transition(cand, now_ts)
    if not (cand and cand.is_state_probe and cand.probe_key) then
        return false
    end
    local st = store.get_probe_state(cand.probe_key)
    if cand.probe_state == "outage" then
        if st.notified_state == "outage" then
            if st.current_state ~= "outage" then
                st.current_state = "outage"
                st.last_checked_at = now_ts
                store.set_probe_state(cand.probe_key, st)
            end
            return false
        end
        local started_at = (st.current_state == "outage" and st.episode_started_at > 0) and st.episode_started_at or now_ts
        local ep = (st.current_state == "outage" and st.episode_id ~= "") and st.episode_id or tostring(started_at)
        local ev_key = cand.probe_key .. "_outage:" .. ep
        store.set_probe_state(cand.probe_key, {
            product = cand.product,
            current_state = "outage",
            notified_state = "normal",
            episode_id = ep,
            episode_started_at = started_at,
            last_checked_at = now_ts,
            last_transition_at = st.last_transition_at,
        })
        cand.episode_id = ep
        cand.episode_started_at = started_at
        cand.event_key = ev_key
        return true
    end

    -- cand.probe_state == "normal"
    if st.notified_state ~= "outage" then
        if st.current_state == "outage" then
            store.set_probe_state(cand.probe_key, {
                product = cand.product,
                current_state = "normal",
                notified_state = "normal",
                episode_id = "",
                episode_started_at = 0,
                last_checked_at = now_ts,
                last_transition_at = st.last_transition_at,
            })
        end
        return false
    end

    local started_at = st.episode_started_at or 0
    local ep = (st.episode_id ~= "") and st.episode_id or tostring(started_at > 0 and started_at or now_ts)
    local ev_key = cand.probe_key .. "_resolved:" .. ep
    if store.has_seen(ev_key) then
        store.set_probe_state(cand.probe_key, {
            product = cand.product,
            current_state = "normal",
            notified_state = "normal",
            episode_id = "",
            episode_started_at = 0,
            last_checked_at = now_ts,
            last_transition_at = now_ts,
        })
        return false
    end

    store.set_probe_state(cand.probe_key, {
        product = cand.product,
        current_state = "normal",
        notified_state = "outage",
        episode_id = ep,
        episode_started_at = started_at,
        last_checked_at = now_ts,
        last_transition_at = st.last_transition_at,
    })
    cand.episode_id = ep
    cand.episode_started_at = started_at
    cand.event_key = ev_key
    -- 轮询间隔并非实际故障时长，起始观测时间只用于关联去重。
    return true
end

local function process_source_candidates(batch, src, candidates)
    local seed_key = "seed:" .. src.id
    local is_seeded = store.has_seen(seed_key)
    local skip_cold = common.cfg_bool("cold_start_skip_history", true) and (not is_seeded)

    local replay_mode = batch.is_manual and (batch.replay_hours or 0) > 0
    local count = candidates.item_count or #candidates
    local newest = candidates.latest_ts or 0
    for _, c in ipairs(candidates) do newest = math.max(newest, c.announced_ts or 0) end
    local stamp = newest > 0 and ("，最新 " .. common.format_cst(newest)) or ""
    local empty = count == 0 and src.kind == "x_rss"
    batch.diagnostics[#batch.diagnostics + 1] = string.format("%s %s · %d 条%s%s",
        empty and "⚠️" or "✅", src.name, count, stamp, empty and "，空时间线" or "")
    if empty then return end
    batch.candidate_count = batch.candidate_count + #candidates

    -- 记录各产品最新快照，供 manual_trigger 汇总展示
    for _, c in ipairs(candidates) do
        if c.product then
            local cur = batch.latest_by_prod[c.product]
            if not cur or (c.announced_ts or 0) >= (cur.announced_ts or 0) then
                batch.latest_by_prod[c.product] = c
            end
        end
    end

    if not batch.is_manual and not is_seeded then
        batch.seed_marks[#batch.seed_marks + 1] = seed_key
    end

    local replay_cutoff = replay_mode and (os.time() - batch.replay_hours * 3600) or 0
    local lookback_min = math.max(5, common.cfg_num("lookback_minutes", 60))
    local lookback_sec = lookback_min * 60
    -- 候选淘汰门槛至少覆盖最大轮询间隔 + 15 分钟余量，避免 poll == lookback 时因 30s tick 抖动漏推边界条目
    local fresh_cutoff_sec = common.fresh_window(src)
    local status_dedup_incident = common.cfg_bool("status_only_start_and_resolved", false)
    local now_ts = os.time()

    local function stash_curated_fallback(cand)
        if not cand or not cand.is_curated_reset or not cand.event_key then return end
        local cur = batch.curated_fallbacks[cand.event_key]
        if not cur or (cand.preverified_structured and not cur.preverified_structured) then
            batch.curated_fallbacks[cand.event_key] = cand
        end
    end

    local function mark_batch_seen(cand)
        batch.seen_in_batch[cand.event_key] = true
        if cand.provider_key then batch.seen_in_batch[cand.provider_key] = true end
        for _, key in ipairs(cand.echoes or {}) do batch.seen_in_batch[key] = true end
    end

    for _, cand in ipairs(candidates) do
        local dup_in_batch = batch.seen_in_batch[cand.event_key]
            or (cand.provider_key and batch.seen_in_batch[cand.provider_key])
        if dup_in_batch then
            batch.duplicate_count = batch.duplicate_count + 1
            -- 同轮若 X 原帖已触发检验、结构化聚合源后到，保留后者作为首判 unrelated 的同轮复核兜底
            stash_curated_fallback(cand)
        else
            local inc_key = status_dedup_incident and cand.incident_notify_key or nil
            local res_key = cand.resolved_once_key
            if batch.is_manual and not replay_mode then
                mark_batch_seen(cand)
            elseif replay_mode then
                mark_batch_seen(cand)
                if not cand.is_state_probe then
                    local dup_inc = (inc_key and batch.seen_incidents[inc_key])
                        or (res_key and batch.seen_incidents[res_key])
                    if not dup_inc and (cand.announced_ts or 0) >= replay_cutoff then
                        if inc_key then batch.seen_incidents[inc_key] = true end
                        if res_key then batch.seen_incidents[res_key] = true end
                        enqueue_or_verify_candidate(batch, cand, lookback_sec, now_ts)
                    end
                end
            elseif skip_cold then
                mark_batch_seen(cand)
                -- 冷启动首轮：写入基线标记，防止旧帖子全部在群里刷屏
                if cand.is_state_probe and cand.probe_key then
                    local pstate = (cand.probe_state == "outage") and "outage" or "normal"
                    batch.baseline_marks[#batch.baseline_marks + 1] = {
                        _probe_baseline = true,
                        probe_key = cand.probe_key,
                        product = cand.product,
                        current_state = pstate,
                        notified_state = pstate,
                        episode_id = (pstate == "outage") and tostring(now_ts) or "",
                        episode_started_at = (pstate == "outage") and now_ts or 0,
                        last_checked_at = now_ts,
                        last_transition_at = now_ts,
                    }
                else
                    if inc_key then batch.seen_incidents[inc_key] = true end
                    if res_key then batch.seen_incidents[res_key] = true end
                    batch.baseline_marks[#batch.baseline_marks + 1] = cand
                end
            elseif cand.is_state_probe and cand.probe_key then
                if prepare_state_probe_transition(cand, now_ts) and not store.has_seen(cand.event_key) then
                    mark_batch_seen(cand)
                    enqueue_or_verify_candidate(batch, cand, lookback_sec, now_ts)
                end
            else
                local seen_already = store.has_seen(cand.event_key) or (cand.provider_key and store.has_seen(cand.provider_key))
                local rescue_key = (cand.preverified_structured and "rescued:struct:" or "rescued:agg:") .. tostring(cand.event_key)
                local can_rescue = seen_already
                    and (cand.is_curated_reset == true)
                    and store.is_unrelated_unnotified(cand.event_key)
                    and not store.has_seen(rescue_key)
                if (not seen_already) or can_rescue then
                    mark_batch_seen(cand)
                    local already_resolved = res_key and (batch.seen_incidents[res_key] or store.has_seen(res_key))
                    local suppressed_stage = inc_key and (batch.seen_incidents[inc_key] or store.has_seen(inc_key))
                    local cutoff_sec = can_rescue and math.max(fresh_cutoff_sec, 180 * 60) or fresh_cutoff_sec
                    -- 列表只精确到日，给当天公告留出整天和跨午夜的轮询间隔。
                    if cand.notice_date then cutoff_sec = cutoff_sec + 86400 end
                    if already_resolved or suppressed_stage then
                        -- 已恢复事故的事后文案修订，或启用了“仅推首次与恢复”时的中间更新，静默记录不再群发
                        batch.suppressed_marks[#batch.suppressed_marks + 1] = {
                            event_key = cand.event_key,
                            product = cand.product,
                            event_kind = "incident_suppressed",
                            title = cand.title,
                            source_url = cand.source_url,
                            announced_ts = cand.announced_ts,
                        }
                    elseif (cand.announced_ts or 0) > 0 and (now_ts - cand.announced_ts > cutoff_sec) then
                        -- 统一溯源时间窗：超出有效窗口的旧条目仅写基线不补发，避免联动触发翻出历史旧帖
                        if can_rescue then
                            store.mark_seen({
                                event_key = rescue_key,
                                product = "_meta",
                                event_kind = "seed",
                                title = cand.title,
                                announced_ts = cand.announced_ts,
                            }, false)
                        else
                            if inc_key then batch.seen_incidents[inc_key] = true end
                            if res_key then batch.seen_incidents[res_key] = true end
                            batch.baseline_marks[#batch.baseline_marks + 1] = cand
                        end
                    else
                        if can_rescue then
                            cand._is_rescue = true
                            store.mark_seen({
                                event_key = rescue_key,
                                product = "_meta",
                                event_kind = "seed",
                                title = cand.title,
                                announced_ts = cand.announced_ts,
                            }, false)
                            jn.log.info(string.format("[%s] 触发结构化聚合源跨轮复核（原记录被判 unrelated）: %s (%s)",
                                common.PLUGIN_NAME, tostring(cand.source_name), tostring(cand.event_key)))
                        end
                        if inc_key then batch.seen_incidents[inc_key] = true end
                        if res_key then batch.seen_incidents[res_key] = true end
                        enqueue_or_verify_candidate(batch, cand, lookback_sec, now_ts)
                    end
                end
            end
        end
    end
end

-- 一轮收齐后优先应用已有基线和结构化信源，结果不受异步返回顺序影响。
local function apply_feeds(batch)
    table.sort(batch.feeds, function(a, b)
        if a.cold ~= b.cold then return not a.cold end
        if a.priority ~= b.priority then return a.priority > b.priority end
        return a.index < b.index
    end)
    -- 已订阅原帖与结构化来源同时命中时才补充正文，不再发起额外回源请求。
    local originals = {}
    for _, feed in ipairs(batch.feeds) do
        if feed.src.kind == "x_rss" then
            for _, item in ipairs(feed.items) do
                if item.x_status_id then originals[item.event_key] = item end
            end
        end
    end
    for _, feed in ipairs(batch.feeds) do
        for _, item in ipairs(feed.items) do
            local post = originals[item.event_key]
            if item.is_curated_reset and post and item.product == post.product
                and item.raw_text ~= post.raw_text then
                item.raw_text = item.raw_text .. "\n对应原帖：" .. post.raw_text
                item.localized = false
            end
        end
        process_source_candidates(batch, feed.src, feed.items)
    end
end

local function submit_feed(batch, request)
    local first = request.sources[1]
    local id, err = jn.http.get_async(first.url, {
        proxy = first.proxy, headers = { ["User-Agent"] = common.UA },
        ctx = { batch_id = batch.id, stage = "feed", request = request },
    })
    if not id or id == 0 then return false, err end
    batch.pending_http = batch.pending_http + 1
    return true
end

local function accept_feed(batch, src, body, reason)
    local ok, items = false, reason
    if body then
        ok, items = pcall(sources.extract_candidates, src, body, batch.needed_products, batch.fetch_all)
    end
    while not ok and src.fallback do
        local next_src = src.fallback
        next_src.index = src.index
        local notice = src.name .. " 请求或解析失败，改用 " .. next_src.name
        batch.diagnostics[#batch.diagnostics + 1] = "↪ " .. notice
        jn.log.warn("[" .. common.PLUGIN_NAME .. "] " .. notice)
        local submitted, err = submit_feed(batch, { sources = { next_src } })
        if submitted then return end
        src, items = next_src, err
    end
    if not ok then
        batch.fail_sources = batch.fail_sources + 1
        local msg = src.name .. " (" .. tostring(items) .. ")"
        batch.errors[#batch.errors + 1] = msg
        jn.log.warn("[" .. common.PLUGIN_NAME .. "] 信源失败 " .. msg)
        return
    end
    batch.ok_sources = batch.ok_sources + 1
    local priority = { agy_json = 4, whenreset_json = 3, whenaireset_rss = 2, whenreset_rss = 1 }
    batch.feeds[#batch.feeds + 1] = {
        src = src, items = items, index = src.index, priority = priority[src.kind] or 0,
        cold = not batch.is_manual and common.cfg_bool("cold_start_skip_history", true)
            and not store.has_seen("seed:" .. src.id),
    }
end

-- 共享同一 URL 的请求，手动检测和状态联动也遵守 WhenReset 的五分钟间隔。
local snapshots = {}
local function request_feeds(batch, list)
    local requests = {}
    for i, src in ipairs(list) do
        src.index = i
        local request = requests[src.url] or { sources = {} }
        requests[src.url] = request
        request.sources[#request.sources + 1] = src
        if src.kind == "whenreset_json" then
            request.key = "wr:snapshot:" .. common.fnv1a_hex(src.url)
        end
    end
    for _, request in pairs(requests) do
        local key = request.key
        local old = key and (snapshots[key] or (jn.cache and jn.cache.get(key)))
        if old and old.until_ts > os.time() then
            for _, src in ipairs(request.sources) do
                accept_feed(batch, src, old.body, old.reason)
            end
        else
            local submitted, err = submit_feed(batch, request)
            if not submitted then
                for _, src in ipairs(request.sources) do accept_feed(batch, src, nil, err) end
            end
        end
    end
    if batch.pending_http == 0 then apply_feeds(batch) end
end

-- --------------------------------------------------------------------
-- 发起一轮轮询（scope: "all" | "status" | "x"）
-- --------------------------------------------------------------------
local custom_due = {}
start_poll = function(is_manual, scope, trigger_reason, incoming)
    if not common.cfg_bool("enabled", true) then return end
    scope = scope or "all"
    if state.running then
        if os.time() - state.started_at > 240 then
            jn.log.warn("[" .. common.PLUGIN_NAME .. "] 上一轮轮询超时，重置状态锁")
            state.running = false
        else
            if scope == "x" and trigger_reason == "status_trigger" then
                state.pending_x_trigger = true
            end
            return
        end
    end

    local subs = common.parse_subscriptions()
    if not is_manual and #subs == 0 then
        -- 没配任何订阅群时，不浪费网络与 Token
        return
    end

    local replay_hours = is_manual and math.max(0, common.cfg_num("manual_replay_hours", 0)) or 0
    local test_target_raw = common.cfg_string("test_group", "")
    local manual_gid, manual_is_private = nil, false
    local ttype, tid = test_target_raw:match("^(%a+):(%d+)$")
    if ttype and tid then
        manual_gid = tonumber(tid)
        manual_is_private = (ttype:lower() == "private" or ttype:lower() == "user")
    else
        manual_gid = tonumber(test_target_raw)
    end
    if (not manual_gid or manual_gid <= 0) and #subs > 0 then
        manual_gid = subs[1].group_id
        manual_is_private = false
    end

    local needed = common.subscribed_products_union(subs)
    local fetch_all = (is_manual and replay_hours == 0)
    if is_manual and replay_hours > 0 then
        local found_sub = false
        if not manual_is_private then
            for _, s in ipairs(subs) do
                if s.group_id == manual_gid then
                    needed = s.products
                    found_sub = true
                    break
                end
            end
        end
        if not found_sub then fetch_all = true end
    end

    local src_list, errors = {}, {}
    if not incoming then
        local list
        local scheduled = trigger_reason == "schedule"
        -- 各自到期的来源合并成一批，共享相同 URL 的请求和同轮去重。
        local read_scope = scope
        if scheduled and scope == "status" then read_scope = "all" end
        if scope == "custom" then read_scope = "x" end
        list, errors = sources.build_source_list(needed, fetch_all, read_scope)
        local now = os.time()
        for _, src in ipairs(list) do
            local include = is_manual or src.mode == "poll"
            if scheduled and include then
                if src.minutes then
                    include = now >= (custom_due[src.id] or 0)
                    if include then custom_due[src.id] = now + src.minutes * 60 end
                elseif scope == "custom" then
                    include = false
                elseif scope == "status" then
                    include = src.product and src.product:match("_status$")
                end
            end
            if include then src_list[#src_list + 1] = src end
        end
    end
    for _, msg in ipairs(errors) do jn.log.warn("[" .. common.PLUGIN_NAME .. "] " .. msg) end
    if #src_list == 0 and not incoming then
        if not is_manual then return end
        errors[#errors + 1] = "未配置匹配的信源，请参考插件 README"
    end

    store.init()

    local default_style = common.norm_style(common.cfg_string("summary_style", "both"), "both")
    local need_persona = (default_style ~= "objective")
    for _, s in ipairs(subs) do
        if s.style and s.style ~= "objective" then
            need_persona = true
            break
        end
    end

    local bid = state.next_batch_id
    state.next_batch_id = bid + 1
    state.used_fallback_provider = false
    local batch = {
        id = bid,
        is_manual = is_manual == true,
        scope = scope,
        trigger_reason = trigger_reason or "",
        status_triggered_change = false,
        replay_hours = replay_hours,
        manual_target_gid = manual_gid,
        manual_is_private = manual_is_private,
        replayed_count = 0,
        subs = subs,
        needed_products = needed,
        need_persona = need_persona,
        pending_http = 0,
        pending_llm = 0,
        total_sources = #src_list,
        ok_sources = 0,
        fail_sources = 0,
        fetch_all = fetch_all, feeds = {},
        errors = errors, diagnostics = {}, duplicate_count = 0,
        candidate_count = 0,
        llm_count = 0,
        seen_in_batch = {},
        seen_incidents = {},
        curated_fallbacks = {},
        baseline_marks = {},
        suppressed_marks = {},
        seed_marks = {},
        latest_by_prod = {},
        finished = false,
    }
    state.batches[bid] = batch
    state.running = true
    local poll_now = os.time()
    state.started_at = poll_now
    if incoming then
        batch.inbox_key = incoming.event_key
        batch.total_sources, batch.ok_sources, batch.candidate_count = 1, 1, 1
        enqueue_or_verify_candidate(batch, incoming, math.max(5, common.cfg_num("lookback_minutes", 60)) * 60, poll_now)
        finish_batch_if_ready(batch)
        return
    end
    if not is_manual then
        state.last_poll_ts = poll_now
        if scope == "all" or scope == "status" then
            state.last_status_poll_ts = poll_now
        end
        if scope == "all" or scope == "x" then
            state.last_x_poll_ts = poll_now
        end
    end

    request_feeds(batch, src_list)
    finish_batch_if_ready(batch)
end

function on_webhook(event)
    return watcher.receive(event)
end

function on_http_response(req_id, ctx, result, err)
    if type(ctx) ~= "table" then return end
    if ctx.stage == "watcher_sync" then return watcher.synced(result, err) end
    local batch = state.batches[ctx.batch_id]
    if not batch or batch.finished then return end

    batch.pending_http = math.max(0, batch.pending_http - 1)
    local status = (type(result) == "table" and tonumber(result.status)) or 0
    local body = (type(result) == "table" and type(result.body) == "string") and result.body or ""
    local ok_resp = (not err) and (status >= 200 and status < 300) and (body ~= "")

    if ctx.stage == "feed" then
        local req = ctx.request
        local reason = err or ("HTTP " .. status)
        if req.key then
            local ttl = ok_resp and 300 or 600
            local snapshot = { until_ts = os.time() + ttl, body = ok_resp and body or nil, reason = reason }
            snapshots[req.key] = snapshot
            if jn.cache then jn.cache.set(req.key, snapshot, ttl) end
        end
        for _, src in ipairs(req.sources) do
            accept_feed(batch, src, ok_resp and body or nil, reason)
        end
        if batch.pending_http == 0 then apply_feeds(batch) end
    elseif ctx.stage == "detail" then
        local cand = ctx.cand
        if ok_resp then
            if cand.notice_kind then
                sources.attach_notice_detail(cand, body)
            elseif cand.status_is_summary_json then
                local comp_sum = sources.parse_summary_components(body, cand.affected)
                if comp_sum then cand.components_summary = comp_sum end
            else
                local ref_ts = (cand.announced_ts and cand.announced_ts > 0) and cand.announced_ts or os.time()
                local timeline = sources.extract_status_timeline(body, cand.desc_raw, ref_ts, ctx.lookback_sec or 3600)
                if timeline and timeline ~= "" then
                    cand.timeline_text = timeline
                end
            end
        end
        submit_candidate_to_llm(batch, cand)
    end

    finish_batch_if_ready(batch)
end

-- --------------------------------------------------------------------
-- 异步 LLM 回调
-- --------------------------------------------------------------------
function on_chat_response(req_id, content, err)
    local job = state.llm_pending[req_id]
    state.llm_pending[req_id] = nil
    if not job then return end

    state.llm_inflight = false
    state.llm_last_ts = os.time()

    local batch = job.batch
    local cand = job.cand
    if not batch or batch.finished then
        schedule_llm_pump(0.2)
        return
    end

    if err and is_transient_llm_err(err) and (job.attempt or 0) < 2 then
        jn.log.warn(string.format("[%s] LLM 暂态异常(第%d次): %s",
            common.PLUGIN_NAME, (job.attempt or 0) + 1, tostring(err)))
        local fb_id = common.cfg_string("fallback_provider_id", "")
        if fb_id ~= "" then
            if switch_temp_provider(fb_id, "主模型暂态异常自动切换") then
                state.used_fallback_provider = true
            end
        end
        job.attempt = (job.attempt or 0) + 1
        table.insert(state.llm_queue, 1, job)
        schedule_llm_pump(2.0, true)
        return
    end

    batch.pending_llm = math.max(0, batch.pending_llm - 1)

    local parsed = nil
    if not err and type(content) == "string" and content ~= "" then
        parsed = llm_mod.parse_llm_result(content, cand)
    elseif err then
        jn.log.warn("[" .. common.PLUGIN_NAME .. "] LLM 回调异常: " .. tostring(err))
    end

    if parsed then
        local min_conf = common.cfg_num("llm_confidence_min", 0.6)
        if parsed.is_relevant and parsed.confidence >= min_conf and parsed.product then
            cand.product = parsed.product
            cand.event_kind = parsed.event_kind
            cand.is_major = parsed.is_major
            cand.title = parsed.title
            cand.scope = parsed.scope
            cand.objective_summary = parsed.objective_summary
            cand.persona_comment = parsed.persona_comment
            dispatch_event_to_groups(batch, cand)
        elseif cand.preverified_structured then
            finalize_llm_fallback(batch, cand)
        else
            local rescue = (not batch.is_manual) and batch.curated_fallbacks and batch.curated_fallbacks[cand.event_key]
            local can_use_rescue = rescue
                and ((not cand.is_curated_reset) or (rescue.preverified_structured and not cand.preverified_structured))
            if can_use_rescue then
                batch.curated_fallbacks[cand.event_key] = nil
                rescue._is_rescue = true
                local rescue_key = (rescue.preverified_structured and "rescued:struct:" or "rescued:agg:") .. tostring(rescue.event_key)
                store.mark_seen({
                    event_key = rescue_key,
                    product = "_meta",
                    event_kind = "seed",
                    title = rescue.title,
                    announced_ts = rescue.announced_ts,
                }, false)
                jn.log.info(string.format("[%s] X 原帖首判 unrelated，改用同轮聚合源复核: %s (%s)",
                    common.PLUGIN_NAME, tostring(rescue.source_name), tostring(rescue.event_key)))
                enqueue_or_verify_candidate(batch, rescue, math.max(5, common.cfg_num("lookback_minutes", 60)) * 60, os.time())
            elseif not batch.is_manual then
                cand.event_kind = "unrelated"
                store.mark_seen(cand, false)
            end
        end
    else
        finalize_llm_fallback(batch, cand)
    end

    finish_batch_if_ready(batch)
    if #state.llm_queue > 0 then
        schedule_llm_pump(common.cfg_num("llm_min_interval", 1.5), true)
    else
        restore_provider_if_needed()
    end
end

-- --------------------------------------------------------------------
-- 定时心跳（30s 检查一次 manual_trigger、静默结束补发、轮询间隔）
-- --------------------------------------------------------------------
local function tick()
    local x_interval = common.cfg_num("poll_interval_minutes", 60)
    local st_interval = common.cfg_num("status_poll_interval_minutes", 20)
    if st_interval <= 0 then st_interval = x_interval end
    local inc_interval = common.cfg_num("status_incident_poll_minutes", 3)
    if state.active_status_incident and inc_interval > 0 and inc_interval < st_interval then
        st_interval = inc_interval
    end
    local now = os.time()

    watcher.sync(now)
    if common.cfg_string("watcher_url", "") ~= "" then watcher.wake() end

    -- 1. 手动触发测试开关
    if not common.cfg_bool("manual_trigger", false) then
        state.manual_done = false
    elseif not state.running and not state.manual_done and common.cfg_bool("enabled", true) then
        state.manual_done = true
        jn.log.info("[" .. common.PLUGIN_NAME .. "] 检测到 manual_trigger 开启，执行诊断抓取...")
        start_poll(true, "all", "manual")
    end

    -- 2. 静默时段刚结束时自动冲刷队列
    local quiet_now = common.is_in_quiet_hours()
    if state.was_quiet and not quiet_now then
        flush_pending_queues()
    end
    state.was_quiet = quiet_now

    -- 3. 分级定时轮询（状态页默认 20 分钟/故障中加速；X 与聚合源默认 60 分钟）
    if common.cfg_bool("enabled", true) then
        local st_due = (st_interval >= 1) and (state.last_status_poll_ts == 0 or (now - state.last_status_poll_ts >= st_interval * 60))
        local x_due = (x_interval >= 1) and (state.last_x_poll_ts == 0 or (now - state.last_x_poll_ts >= x_interval * 60))
        local scope = st_due and (x_due and "all" or "status") or (x_due and "x" or "custom")
        start_poll(false, scope, "schedule")
    end

    if jn.timer and jn.timer.after then
        jn.timer.after(30, { action = "tick" })
    end
end

function on_timer_response(req_id, ctx, result, err)
    if err then
        jn.log.warn("[" .. common.PLUGIN_NAME .. "] 定时器回调异常: " .. tostring(err))
        if type(ctx) == "table" and ctx.action == "tick" and jn.timer and jn.timer.after then
            jn.timer.after(30, { action = "tick" })
        end
        return
    end
    if type(ctx) ~= "table" then return end
    if ctx.action == "tick" then
        tick()
    elseif ctx.action == "watcher_pump" then
        watcher.pump(state.running, start_poll)
    elseif ctx.action == "llm_pump" then
        state.llm_pump_scheduled = false
        pump_llm_queue(ctx.waited == true)
    elseif ctx.action == "send_pump" then
        pump_send_queue()
    end
end

-- 可选支持通过 Bot 后台 CronJob 手动/定时触发增量检测
function on_cronjob(event)
    jn.log.info("[" .. common.PLUGIN_NAME .. "] 收到 CronJob 触发，执行一轮 AI 重置与状态检测...")
    start_poll(false)
end

-- --------------------------------------------------------------------
-- 启动入口
-- --------------------------------------------------------------------
jn.log.info("[" .. common.PLUGIN_NAME .. "] AI 重置与服务状态监控插件已加载")
if jn.timer and jn.timer.after then
    jn.timer.after(10, { action = "tick" })
end
