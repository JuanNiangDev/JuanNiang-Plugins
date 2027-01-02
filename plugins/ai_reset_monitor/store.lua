-- store.lua — PostgreSQL 持久化去重、基线记录、静默队列与诊断状态读取

return function(jn, common)
    local M = {}

    local TABLE_SEEN = "pluggin_ai_reset_monitor_seen"
    local TABLE_PENDING = "pluggin_ai_reset_monitor_pending"
    local TABLE_PROBE = "pluggin_ai_reset_monitor_probe_state"
    local TABLE_INBOX = "pluggin_ai_reset_monitor_inbox"

    local db_ready = false
    local mem_seen = {}
    local probe_cache = {}

    local function to_bool(v)
        if v == true or v == 1 then return true end
        local s = tostring(v or ""):lower()
        return s == "t" or s == "true" or s == "1"
    end

    function M.init()
        if db_ready or not (jn.database and jn.database.exec) then return end
        local sql = [[
            CREATE TABLE IF NOT EXISTS ]] .. TABLE_SEEN .. [[ (
                event_key VARCHAR(255) PRIMARY KEY,
                product VARCHAR(64) NOT NULL,
                event_kind VARCHAR(64) NOT NULL DEFAULT '',
                title TEXT NOT NULL DEFAULT '',
                source_url TEXT NOT NULL DEFAULT '',
                announced_ts BIGINT NOT NULL DEFAULT 0,
                payload_json TEXT NOT NULL DEFAULT '',
                notified BOOLEAN NOT NULL DEFAULT FALSE,
                created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
            );
            CREATE INDEX IF NOT EXISTS idx_arm_seen_prod_ts
                ON ]] .. TABLE_SEEN .. [[ (product, announced_ts DESC);

            CREATE TABLE IF NOT EXISTS ]] .. TABLE_PENDING .. [[ (
                id SERIAL PRIMARY KEY,
                group_id BIGINT NOT NULL,
                event_key VARCHAR(255) NOT NULL,
                product VARCHAR(64) NOT NULL,
                message_text TEXT NOT NULL,
                created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
                UNIQUE (group_id, event_key)
            );
            CREATE INDEX IF NOT EXISTS idx_arm_pending_gid
                ON ]] .. TABLE_PENDING .. [[ (group_id, id);

            CREATE TABLE IF NOT EXISTS ]] .. TABLE_INBOX .. [[ (
                event_key VARCHAR(255) PRIMARY KEY,
                source_id VARCHAR(128) NOT NULL,
                payload_json TEXT NOT NULL,
                retry_at BIGINT NOT NULL DEFAULT 0,
                created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
            );

            CREATE TABLE IF NOT EXISTS ]] .. TABLE_PROBE .. [[ (
                probe_key VARCHAR(128) PRIMARY KEY,
                product VARCHAR(64) NOT NULL DEFAULT '',
                current_state VARCHAR(32) NOT NULL DEFAULT 'normal',
                notified_state VARCHAR(32) NOT NULL DEFAULT 'normal',
                episode_id VARCHAR(64) NOT NULL DEFAULT '',
                episode_started_at BIGINT NOT NULL DEFAULT 0,
                last_checked_at BIGINT NOT NULL DEFAULT 0,
                last_transition_at BIGINT NOT NULL DEFAULT 0,
                updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
            );
        ]]
        local _, err = jn.database.exec(sql)
        if err then
            jn.log.warn("[" .. common.PLUGIN_NAME .. "] 初始化数据库表失败: " .. tostring(err))
        else
            db_ready = true
        end
    end

    function M.receive(source_id, cand)
        M.init()
        local _, err = jn.database.exec("INSERT INTO " .. TABLE_INBOX ..
            " (event_key, source_id, payload_json) VALUES (?, ?, ?) ON CONFLICT (event_key) DO NOTHING",
            { cand.event_key, source_id, jn.json.encode(cand) })
        return not err
    end

    function M.next_received()
        M.init()
        local rows = jn.database.query("SELECT event_key, source_id, payload_json FROM " .. TABLE_INBOX ..
            " WHERE retry_at <= ? ORDER BY created_at LIMIT 1", { os.time() })
        return rows and rows[1]
    end

    function M.finish_received(key, discard)
        if not discard then
            -- 模型不可用或写入已见表失败时保留待处理项。
            jn.database.exec("UPDATE " .. TABLE_INBOX .. " SET retry_at = ? WHERE event_key = ?", { os.time() + 120, key })
        end
        local check = discard and "" or (" AND EXISTS (SELECT 1 FROM " .. TABLE_SEEN .. " WHERE event_key = ?)")
        jn.database.exec("DELETE FROM " .. TABLE_INBOX .. " WHERE event_key = ?" .. check,
            discard and { key } or { key, key })
    end

    local function cache_key(event_key)
        return "arm:seen:" .. common.fnv1a_hex(event_key) .. ":" .. event_key:sub(1, 64)
    end

    function M.get_seen_info(event_key, require_meta)
        if not event_key or event_key == "" then
            return { event_kind = "", notified = false }
        end
        local mem = mem_seen[event_key]
        if type(mem) == "table" and (not require_meta or mem.event_kind ~= nil) then
            return mem
        end
        if jn.cache and jn.cache.get then
            local c = jn.cache.get(cache_key(event_key))
            if type(c) == "table" and c.seen and (not require_meta or c.event_kind ~= nil) then
                local info = {
                    event_kind = tostring(c.event_kind or ""),
                    notified = to_bool(c.notified),
                }
                if c.event_kind ~= nil then
                    mem_seen[event_key] = info
                end
                return info
            end
        end
        if jn.database and jn.database.query then
            M.init()
            local rows, err = jn.database.query(
                "SELECT event_key, event_kind, notified FROM " .. TABLE_SEEN .. " WHERE event_key = ? LIMIT 1",
                { event_key }
            )
            if not err and type(rows) == "table" and #rows > 0 then
                local r = rows[1]
                local info = {
                    event_kind = tostring(r.event_kind or ""),
                    notified = to_bool(r.notified),
                }
                mem_seen[event_key] = info
                if jn.cache and jn.cache.set then
                    jn.cache.set(cache_key(event_key), {
                        seen = true,
                        event_kind = info.event_kind,
                        notified = info.notified,
                    }, 30 * 86400)
                end
                return info
            end
        end
        return nil
    end

    function M.has_seen(event_key)
        if not event_key or event_key == "" then return true end
        return M.get_seen_info(event_key, false) ~= nil
    end

    function M.is_unrelated_unnotified(event_key)
        if not event_key or event_key == "" then return false end
        local info = M.get_seen_info(event_key, true)
        return type(info) == "table" and info.event_kind == "unrelated" and not info.notified
    end

    function M.count_seen()
        if not (jn.database and jn.database.query) then return 0 end
        M.init()
        local rows, err = jn.database.query("SELECT COUNT(*) AS cnt FROM " .. TABLE_SEEN)
        if err or type(rows) ~= "table" or #rows == 0 then return 0 end
        return tonumber(rows[1].cnt) or 0
    end

    function M.mark_seen(ev, notified)
        if not ev or not ev.event_key or ev.event_key == "" then return end

        local function persist_row(key, prod, kind, ttl, url, ts, pjson, is_notified)
            local prev = type(mem_seen[key]) == "table" and mem_seen[key] or nil
            local upgrading_unrelated = prev and prev.event_kind == "unrelated" and not prev.notified
            local final_notified = (prev and prev.notified) or (is_notified == true)
            local final_kind = (not prev or upgrading_unrelated or (is_notified == true and tostring(kind or "") ~= "unrelated"))
                and tostring(kind or "") or prev.event_kind
            mem_seen[key] = { event_kind = final_kind, notified = final_notified }
            if jn.cache and jn.cache.set then
                jn.cache.set(cache_key(key), {
                    seen = true,
                    event_kind = final_kind,
                    notified = final_notified,
                }, 30 * 86400)
            end
            if not (jn.database and jn.database.exec) then return end
            M.init()
            local sql = [[
                INSERT INTO ]] .. TABLE_SEEN .. [[
                    (event_key, product, event_kind, title, source_url, announced_ts, payload_json, notified)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (event_key) DO UPDATE SET
                    product = CASE
                        WHEN ]] .. TABLE_SEEN .. [[.event_kind = 'unrelated' AND NOT ]] .. TABLE_SEEN .. [[.notified
                        THEN EXCLUDED.product ELSE ]] .. TABLE_SEEN .. [[.product END,
                    event_kind = CASE
                        WHEN (]] .. TABLE_SEEN .. [[.event_kind = 'unrelated' AND NOT ]] .. TABLE_SEEN .. [[.notified)
                             OR (EXCLUDED.notified AND EXCLUDED.event_kind <> 'unrelated')
                        THEN EXCLUDED.event_kind ELSE ]] .. TABLE_SEEN .. [[.event_kind END,
                    title = CASE
                        WHEN (]] .. TABLE_SEEN .. [[.event_kind = 'unrelated' AND NOT ]] .. TABLE_SEEN .. [[.notified)
                             OR (EXCLUDED.notified AND EXCLUDED.event_kind <> 'unrelated')
                        THEN EXCLUDED.title ELSE ]] .. TABLE_SEEN .. [[.title END,
                    source_url = CASE
                        WHEN (]] .. TABLE_SEEN .. [[.event_kind = 'unrelated' AND NOT ]] .. TABLE_SEEN .. [[.notified)
                             OR (EXCLUDED.notified AND EXCLUDED.event_kind <> 'unrelated')
                        THEN EXCLUDED.source_url ELSE ]] .. TABLE_SEEN .. [[.source_url END,
                    payload_json = CASE
                        WHEN (]] .. TABLE_SEEN .. [[.event_kind = 'unrelated' AND NOT ]] .. TABLE_SEEN .. [[.notified)
                             OR (EXCLUDED.notified AND EXCLUDED.event_kind <> 'unrelated')
                        THEN EXCLUDED.payload_json ELSE ]] .. TABLE_SEEN .. [[.payload_json END,
                    notified = ]] .. TABLE_SEEN .. [[.notified OR EXCLUDED.notified
            ]]
            local _, err = jn.database.exec(sql, {
                tostring(key):sub(1, 250),
                tostring(prod or ""),
                tostring(kind or ""),
                tostring(ttl or ""),
                tostring(url or ""),
                tonumber(ts) or 0,
                tostring(pjson or ""),
                is_notified == true,
            })
            if err then
                jn.log.warn("[" .. common.PLUGIN_NAME .. "] 写入 seen 记录失败: " .. tostring(err))
            end
        end

        local payload_json = ""
        if ev.event_kind ~= "incident_suppressed" and ev.event_kind ~= "incident_notified" then
            local ok, enc = pcall(jn.json.encode, {
                scope = ev.scope or "",
                objective_summary = ev.objective_summary or "",
                persona_comment = ev.persona_comment or "",
                is_major = ev.is_major == true,
                source_name = ev.source_name or "",
                impact = ev.impact or "",
                stage_label = ev.stage_label or "",
                components_summary = ev.components_summary or "",
            })
            if ok and type(enc) == "string" then payload_json = enc end
        end

        persist_row(ev.event_key, ev.product, ev.event_kind, ev.title, ev.source_url, ev.announced_ts, payload_json, notified)

        for _, key in ipairs(ev.echoes or {}) do
            persist_row(key, "_meta", "seed", "", "", ev.announced_ts, "", false)
        end
        if ev.provider_key and ev.provider_key ~= ev.event_key then
            persist_row(ev.provider_key, "_meta", "seed", "", "", ev.announced_ts, "", false)
        end

        if (ev.event_kind == "status_incident" or ev.event_kind == "status_resolved")
            and ev.incident_notify_key and ev.incident_notify_key ~= "" then
            persist_row(ev.incident_notify_key, "_meta", "incident_notified", ev.title, ev.source_url, ev.announced_ts, "", notified)
        end
        if ev.event_kind == "status_resolved" and ev.resolved_once_key and ev.resolved_once_key ~= "" then
            persist_row(ev.resolved_once_key, "_meta", "incident_notified", ev.title, ev.source_url, ev.announced_ts, "", notified)
        end
    end

    local function probe_cache_key(probe_key)
        return "arm:probe:" .. tostring(probe_key)
    end

    local function norm_probe_record(probe_key, raw)
        local r = type(raw) == "table" and raw or {}
        local cur = (tostring(r.current_state or "normal") == "outage") and "outage" or "normal"
        local not_st = (tostring(r.notified_state or "normal") == "outage") and "outage" or "normal"
        return {
            probe_key = tostring(probe_key),
            product = tostring(r.product or ""),
            current_state = cur,
            notified_state = not_st,
            episode_id = tostring(r.episode_id or ""),
            episode_started_at = tonumber(r.episode_started_at) or 0,
            last_checked_at = tonumber(r.last_checked_at) or 0,
            last_transition_at = tonumber(r.last_transition_at) or 0,
        }
    end

    -- 可变状态机存储（与只增不删的 seen 去重账本彻底隔离）
    function M.get_probe_state(probe_key)
        if not probe_key or probe_key == "" then
            return norm_probe_record("", nil)
        end
        if probe_cache[probe_key] then
            return norm_probe_record(probe_key, probe_cache[probe_key])
        end
        if jn.cache and jn.cache.get then
            local ok_c, c = pcall(jn.cache.get, probe_cache_key(probe_key))
            if ok_c and type(c) == "table" and c.probe_key then
                local rec = norm_probe_record(probe_key, c)
                probe_cache[probe_key] = rec
                return norm_probe_record(probe_key, rec)
            end
        end
        if jn.database and jn.database.query then
            M.init()
            local rows, err = jn.database.query(
                "SELECT probe_key, product, current_state, notified_state, episode_id, episode_started_at, last_checked_at, last_transition_at FROM " .. TABLE_PROBE .. " WHERE probe_key = ? LIMIT 1",
                { tostring(probe_key) }
            )
            if not err and type(rows) == "table" and #rows > 0 then
                local rec = norm_probe_record(probe_key, rows[1])
                probe_cache[probe_key] = rec
                if jn.cache and jn.cache.set then
                    pcall(jn.cache.set, probe_cache_key(probe_key), rec, 30 * 86400)
                end
                return norm_probe_record(probe_key, rec)
            end
        end
        return norm_probe_record(probe_key, nil)
    end

    function M.set_probe_state(probe_key, raw)
        if not probe_key or probe_key == "" then return end
        local rec = norm_probe_record(probe_key, raw)
        probe_cache[probe_key] = rec
        if jn.cache and jn.cache.set then
            pcall(jn.cache.set, probe_cache_key(probe_key), rec, 30 * 86400)
        end
        if jn.database and jn.database.exec then
            M.init()
            local sql = [[
                INSERT INTO ]] .. TABLE_PROBE .. [[
                    (probe_key, product, current_state, notified_state, episode_id, episode_started_at, last_checked_at, last_transition_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, NOW())
                ON CONFLICT (probe_key) DO UPDATE SET
                    product = EXCLUDED.product,
                    current_state = EXCLUDED.current_state,
                    notified_state = EXCLUDED.notified_state,
                    episode_id = EXCLUDED.episode_id,
                    episode_started_at = EXCLUDED.episode_started_at,
                    last_checked_at = EXCLUDED.last_checked_at,
                    last_transition_at = EXCLUDED.last_transition_at,
                    updated_at = NOW()
            ]]
            local _, err = jn.database.exec(sql, {
                rec.probe_key,
                rec.product,
                rec.current_state,
                rec.notified_state,
                rec.episode_id,
                rec.episode_started_at,
                rec.last_checked_at,
                rec.last_transition_at,
            })
            if err then
                jn.log.warn("[" .. common.PLUGIN_NAME .. "] 更新探针状态失败: " .. tostring(err))
            end
        end
    end

    function M.enqueue_pending(group_id, event_key, product, message_text)
        if not (jn.database and jn.database.exec) then return false end
        M.init()
        local sql = [[
            INSERT INTO ]] .. TABLE_PENDING .. [[ (group_id, event_key, product, message_text)
            VALUES (?, ?, ?, ?)
            ON CONFLICT (group_id, event_key) DO NOTHING
        ]]
        local _, err = jn.database.exec(sql, {
            tonumber(group_id) or 0,
            tostring(event_key):sub(1, 250),
            tostring(product or ""),
            tostring(message_text or ""),
        })
        if err then
            jn.log.warn("[" .. common.PLUGIN_NAME .. "] 静默队列入队失败: " .. tostring(err))
            return false
        end
        return true
    end

    function M.list_pending_groups()
        if not (jn.database and jn.database.query) then return {} end
        M.init()
        local rows, err = jn.database.query(
            "SELECT DISTINCT group_id FROM " .. TABLE_PENDING .. " ORDER BY group_id"
        )
        if err or type(rows) ~= "table" then return {} end
        local out = {}
        for _, r in ipairs(rows) do
            local gid = tonumber(r.group_id)
            if gid and gid > 0 then out[#out + 1] = gid end
        end
        return out
    end

    function M.take_pending_for_group(group_id)
        if not (jn.database and jn.database.query) then return {} end
        M.init()
        local rows, err = jn.database.query(
            "SELECT id, event_key, product, message_text FROM " .. TABLE_PENDING ..
            " WHERE group_id = ? ORDER BY id ASC",
            { tonumber(group_id) or 0 }
        )
        if err or type(rows) ~= "table" then return {} end
        return rows
    end

    function M.delete_pending_ids(ids)
        if not ids or #ids == 0 or not (jn.database and jn.database.exec) then return end
        for _, id in ipairs(ids) do
            jn.database.exec("DELETE FROM " .. TABLE_PENDING .. " WHERE id = ?", { tonumber(id) or 0 })
        end
    end

    function M.latest_per_product()
        if not (jn.database and jn.database.query) then return {} end
        M.init()
        local sql = [[
            SELECT DISTINCT ON (product)
                product, event_kind, title, source_url, announced_ts, payload_json
            FROM ]] .. TABLE_SEEN .. [[
            ORDER BY product, announced_ts DESC, created_at DESC
        ]]
        local rows, err = jn.database.query(sql)
        if err or type(rows) ~= "table" then return {} end
        return rows
    end

    function M.recent_for_product(product, lookback_sec, now_ts, limit)
        if not product or product == "" or not (jn.database and jn.database.query) then return {} end
        M.init()
        local cutoff = (now_ts or os.time()) - math.max(60, tonumber(lookback_sec) or 3600)
        local cap = math.max(1, tonumber(limit) or 20)
        local sql = [[
            SELECT event_key, product, event_kind, title, source_url, announced_ts, payload_json
            FROM ]] .. TABLE_SEEN .. [[
            WHERE product = ?
              AND announced_ts BETWEEN ? AND ?
              AND event_kind NOT IN ('', 'unrelated', 'seed', 'active', 'cleared', 'incident_suppressed', 'incident_notified')
            ORDER BY announced_ts DESC, created_at DESC
            LIMIT ?
        ]]
        local rows, err = jn.database.query(sql, { product, cutoff, now_ts or os.time(), cap })
        if err or type(rows) ~= "table" then return {} end
        local asc = {}
        for i = #rows, 1, -1 do
            asc[#asc + 1] = rows[i]
        end
        return asc
    end

    function M.has_open_status_incident(now_ts)
        if not (jn.database and jn.database.query) then return false end
        M.init()
        local cutoff = (now_ts or os.time()) - 6 * 3600
        local sql = [[
            SELECT DISTINCT ON (product) product, event_kind, announced_ts
            FROM ]] .. TABLE_SEEN .. [[
            WHERE RIGHT(product, 7) = '_status'
              AND announced_ts >= ?
              AND event_kind IN ('status_incident', 'status_resolved')
            ORDER BY product, announced_ts DESC, created_at DESC
        ]]
        local rows, err = jn.database.query(sql, { cutoff })
        if err or type(rows) ~= "table" then return false end
        for _, r in ipairs(rows) do
            if r.event_kind == "status_incident" then return true end
        end
        return false
    end

    return M
end
