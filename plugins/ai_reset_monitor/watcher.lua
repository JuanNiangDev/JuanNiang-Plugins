-- 来源只在卷娘维护。watcher 只接收抓取地址、来源 ID 和间隔。
return function(jn, common, sources, store)
    local M = {}
    local last_sync, last_body, scheduled = 0, nil, false

    function M.active()
        local active = {}
        if common.cfg_bool("enabled", true) then
            local needed = common.subscribed_products_union(common.parse_subscriptions())
            for _, src in ipairs(sources.build_source_list(needed, false, "x")) do
                if src.mode == "push" then active[src.id] = src end
            end
        end
        return active
    end

    function M.sync(now)
        local url = common.cfg_string("watcher_url", ""):gsub("/+$", "")
        local client = common.cfg_string("watcher_client", "")
        local token = common.cfg_string("watcher_token", "")
        local feeds = {}
        for id, src in pairs(M.active()) do
            feeds[id] = { url = src.url, interval_seconds = src.minutes * 60, max_age_seconds = common.fresh_window(src) }
        end
        if url == "" or not client:match("^[%w_%-]+$") or token == "" then
            if next(feeds) and now - last_sync >= 300 then
                jn.log.warn("[ai_reset_monitor] 主动源需要配置 watcher_url、watcher_client 和 watcher_token")
                last_sync = now
            end
            return
        end
        local body = next(feeds) and jn.json.encode({ feeds = feeds }) or '{"feeds":{}}'
        if last_body == body and now - last_sync < 300 then return end
        local id = jn.http.post_async(url .. "/api/subscriptions/" .. client, "application/json", body, {
            headers = { Authorization = "Bearer " .. token }, ctx = { stage = "watcher_sync" },
        })
        if id and id ~= 0 then last_sync, last_body = now, body
        else jn.log.warn("[ai_reset_monitor] 无法提交 watcher 同步请求") end
    end

    function M.synced(result, err)
        if err or not result or tonumber(result.status) ~= 204 then
            last_body = nil
            jn.log.warn("[ai_reset_monitor] watcher 同步失败，下次心跳重试")
        end
    end

    function M.wake()
        if scheduled then return end
        scheduled = true
        jn.timer.after(0.1, { action = "watcher_pump" })
    end

    function M.receive(event)
        local hook = event.webhook
        local data = hook and hook.payload
        if not hook or hook.method ~= "POST" or not data or data.event ~= "rss.new_item"
            or type(data.item) ~= "table" then return false, "invalid event" end
        local src = M.active()[data.source_id]
        if not src then return false, "inactive source" end
        local it = data.item
        local link, raw = common.trim(it.link or ""), it.content or ""
        local xid, xurl = sources.extract_x_status_id(link .. " " .. raw)
        local cand = sources.reset_item(src, {
            title = common.clean_html(it.title or ""), desc = common.clean_html(raw),
            guid = it.guid or "", link = link, ts = tonumber(it.published_at) or 0,
            x_status_id = xid, x_status_url = xurl,
        })
        if cand and not store.has_seen(cand.event_key) then
            if not store.receive(src.id, cand) then return false, "inbox unavailable" end
            M.wake()
        end
        return true, "accepted"
    end

    function M.pump(running, start_poll)
        scheduled = false
        if running or not common.cfg_bool("enabled", true) then return end
        local row = store.next_received()
        if not row then return end
        local src = M.active()[row.source_id]
        if not src or store.has_seen(row.event_key) then
            store.finish_received(row.event_key, not src)
            M.wake()
            return
        end
        local cand = jn.json.decode(row.payload_json)
        local ts = tonumber(cand.announced_ts) or 0
        -- X 的 RSS 可能漏掉 pubDate，原帖 ID 仍包含毫秒时间。
        if src.kind == "x_rss" and ts <= 0 and cand.x_status_id and #cand.x_status_id >= 18 then
            ts = math.floor((math.floor(tonumber(cand.x_status_id) / 4194304) + 1288834974657) / 1000)
            cand.announced_ts = ts
        end
        if ts > 0 and os.time() - ts > common.fresh_window(src) then
            store.mark_seen(cand, false)
            store.finish_received(row.event_key)
            jn.log.info("[ai_reset_monitor] 已过滤过期主动条目 " .. row.event_key)
            M.wake()
            return
        end
        start_poll(false, "push", "webhook", cand)
    end

    return M
end
