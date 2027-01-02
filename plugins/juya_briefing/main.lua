local jn = require("jn")

local function module(name, ...)
    local src = assert(jn.file.read(name .. ".lua"))
    local factory = assert(loadstring(src, name .. ".lua"))()
    return factory(...)
end

local function cfg(key, default)
    local v = jn.config.get(key)
    if v == nil or v == "" then return default end
    if type(default) == "number" then return tonumber(v) or default end
    if type(default) == "boolean" then return v ~= false and v ~= "false" and v ~= "0" and v ~= 0 end
    return tostring(v)
end

local function exec(sql, args)
    local n, err = jn.database.exec(sql, args)
    if err then error(err) end
    return n
end

local function query(sql, args)
    local rows, err = jn.database.query(sql, args)
    if err then error(err) end
    return rows or {}
end

local juya = module("juya")
local render = module("render", jn, cfg)
local delivery = module("delivery", jn, cfg, render, exec, query)
local inbox = "pluggin_juya_briefing_inbox"
local ready, scheduled, fetching, next_sync = false, false, nil, 0

local cleanup_date, trigger_state
local function init()
    if ready then return end
    exec("CREATE TABLE IF NOT EXISTS " .. inbox .. [[ (
        slot TEXT PRIMARY KEY, issue_date TEXT NOT NULL, action TEXT NOT NULL, body TEXT NOT NULL,
        revision INTEGER NOT NULL, retry_at BIGINT NOT NULL, attempts INTEGER NOT NULL
    )]])
    delivery.init()
    ready = true
end

local function clock()
    local ts = os.time() + 8 * 3600
    return os.date("!%Y-%m-%d", ts), math.floor(ts % 86400 / 60)
end

local function window()
    local h, m = cfg("send_time", "11:30"):match("^(%d%d?):(%d%d)$")
    if not h or tonumber(h) > 23 or tonumber(m) > 59 then error("send_time 格式错误") end
    local start = tonumber(h) * 60 + tonumber(m)
    return start, math.min(1440, start + 1 + math.max(0, math.floor(cfg("catchup_hours", 3) * 60)))
end

local function resolve_feeds()
    local rss, issue = "", ""
    local list = jn.config.get("feeds")
    if type(list) == "table" then
        for _, v in ipairs(list) do
            local u = tostring(v or "")
            if u ~= "" then
                if u:find("{date}", 1, true) then
                    if issue == "" then issue = u end
                elseif not u:find("/issues/", 1, true) then
                    if rss == "" then rss = u end
                end
            end
        end
    end
    if rss == "" and issue == "" then rss = "https://daily.juya.uk/rss.xml" end
    if issue == "" then issue = (rss:match("^https?://[^/]+") or "") .. "/issues/{date}/" end
    return rss, issue
end

local function issue_url(date)
    local _, template = resolve_feeds()
    return (template:gsub("{date}", date))
end

local function active()
    return cfg("enabled", true) and cfg("delivery_mode", "poll") == "push"
end

local function sync()
    if os.time() < next_sync then return end
    next_sync = os.time() + 300
    local url = cfg("watcher_url", ""):gsub("/+$", "")
    local client, token = cfg("watcher_client", "neo2-juya"), cfg("watcher_token", "")
    local rss = resolve_feeds()
    if url == "" or not client:match("^[%w_%-]+$") or token == "" then
        if active() then jn.log.warn("[juya] 主动模式需配置 watcher 地址、独立客户端和令牌") end
        return
    end
    local body = '{"plugin":"juya_briefing","feeds":{}}'
    if active() and rss ~= "" then
        local _, deadline = window()
        body = jn.json.encode({plugin = "juya_briefing", feeds = {juya = {
            policy = "daily", url = rss, interval_seconds = math.floor(cfg("watch_interval_minutes", 5) * 60),
            active_hours = cfg("active_hours", "07:00-15:00"), deadline_minute = deadline, notify_updates = true,
        }}})
    end
    local id = jn.http.post_async(url .. "/api/subscriptions/" .. client, "application/json", body,
        {headers = {Authorization = "Bearer " .. token}, ctx = {stage = "sync"}})
    if not id or id == 0 then next_sync = 0 end
end

local function wake()
    if scheduled then return end
    scheduled = true
    jn.timer.after(0.3, {action = "pump"})
end

-- 同一期只有一个自动入口。订正递增版本，使旧 HTTP 回包失效。
local function insert(slot, date, action, body, update)
    local conflict = update and [[DO UPDATE SET issue_date=excluded.issue_date,action=excluded.action,
        body=excluded.body,revision=]] .. inbox .. [[.revision+1,retry_at=0,attempts=0]] or "DO NOTHING"
    exec("INSERT INTO " .. inbox .. [[ (slot,issue_date,action,body,revision,retry_at,attempts)
        VALUES (?,?,?,?,1,0,0) ON CONFLICT(slot) ]] .. conflict, {slot, date, action, body})
end

local function receive(event)
    local hook = event.webhook
    local data = hook and hook.payload
    if not hook or hook.method ~= "POST" or type(data) ~= "table" or type(data.item) ~= "table"
        or (data.event ~= "rss.new_item" and data.event ~= "rss.updated_item") then
        return false, "invalid event"
    end
    local date, minute = clock()
    local _, deadline = window()
    local link = tostring(data.item.link or ""):gsub("/$", "")
    if not active() or data.source_id ~= "juya" or minute >= deadline
        or link ~= issue_url(date):gsub("/$", "") or not link:find("/issues/" .. date, 1, true) then
        return true, "filtered"
    end
    init()
    if not delivery.needed(date, "auto") then return true, "filtered" end
    insert("auto", date, "auto", data.item.content or "", true)
    wake()
    return true, "accepted"
end

function on_webhook(event)
    local ok, result, reply = pcall(receive, event)
    if ok then return result, reply end
    jn.log.warn("[juya] 收件失败 " .. tostring(result))
    return false, "retry"
end

local function finish(row)
    if row.slot == "manual" then
        exec("UPDATE " .. inbox .. " SET action='done',body='' WHERE slot='manual'")
    else
        exec("DELETE FROM " .. inbox .. " WHERE slot=? AND revision=?", {row.slot, row.revision})
    end
    wake()
end

local function retry(row, reason, unpublished)
    local count = tonumber(row.attempts) + 1
    if row.slot ~= "auto" and count >= 4 then
        jn.log.warn("[juya] 手动请求未完成 " .. reason)
        return finish(row)
    end
    local delay = unpublished and 300 or math.min(300, 30 * 2 ^ math.min(count - 1, 4))
    exec("UPDATE " .. inbox .. " SET retry_at=?,attempts=? WHERE slot=? AND revision=?",
        {os.time() + delay, count, row.slot, row.revision})
    jn.log.warn("[juya] " .. reason .. "，" .. delay .. " 秒后重试")
end

local function prepare(row, body)
    if not body or body == "" then return false end
    local canonical = body:match('<link[^>]-rel="canonical"[^>]-href="([^"]+)"')
    if canonical and canonical:gsub("/$", "") ~= issue_url(row.issue_date):gsub("/$", "") then return false end
    local cats = juya.parse_issue(body)
    if #cats == 0 then return false end
    local date = row.issue_date
    local plan = render.plan(date, issue_url(date), body, cats)
    if plan then delivery.enqueue(date, row.action, plan)
    else
        jn.log.info("[juya] 分类或条数设置已排除所有新闻")
        if row.action == "auto" then
            exec("UPDATE " .. inbox .. " SET action='done',body='' WHERE slot='auto'")
            return true
        end
    end
    finish(row)
    return true
end

local function fetch(row, stage)
    local url = stage == "rss" and resolve_feeds() or issue_url(row.issue_date)
    local id = jn.http.get_async(url, {ctx = {stage = stage, slot = row.slot, revision = row.revision}})
    if not id or id == 0 then return retry(row, "无法提交抓取请求") end
    fetching = {id = id, until_ts = os.time() + 90}
end

local function allowed(row)
    if row.action == "preview" then return true end
    local today, minute = clock()
    if today ~= row.issue_date then return false end
    if row.action ~= "auto" then return true end
    local start, deadline = window()
    return minute < deadline and (minute >= start or (active() and cfg("send_on_publish", true)))
end

local function response(id, ctx, result, err)
    if ctx.stage == "sync" then
        if err or not result or tonumber(result.status) ~= 204 then
            next_sync = 0
            jn.log.warn("[juya] watcher 同步失败 " .. tostring(result and result.status or "network"))
        end
        return
    end
    if not fetching or id ~= fetching.id then return end
    fetching = nil
    if not cfg("enabled", true) then return end
    local row = query("SELECT * FROM " .. inbox .. " WHERE slot=? AND revision=?", {ctx.slot, ctx.revision})[1]
    if not row or row.action == "done" or not allowed(row) then return wake() end
    local status = tonumber(result and result.status)
    local body = not err and status == 200 and result.body or ""
    if ctx.stage == "rss" then body = juya.from_feed(body, issue_url(row.issue_date)) end
    if prepare(row, body) then return end
    if ctx.stage == "rss" and cfg("content_source", "auto") == "auto" then return fetch(row, "html") end
    retry(row, ctx.stage .. " 尚未出刊或正文不可用 " .. tostring(status or "network"), status == 404 or status == 200)
end

function on_http_response(id, ctx, result, err)
    local ok, msg = pcall(response, id, ctx, result, err)
    if not ok then jn.log.error("[juya] HTTP 回调失败 " .. tostring(msg)) end
end

local function pump()
    if not cfg("enabled", true) then return end
    init()
    local today, minute = clock()
    local _, deadline = window()
    if delivery.step(today, minute >= deadline) then return wake() end
    if fetching and os.time() < fetching.until_ts then return end
    local rows = query("SELECT * FROM " .. inbox ..
        " WHERE action<>'done' AND retry_at<=? ORDER BY slot DESC", {os.time()})
    for _, row in ipairs(rows) do
        if allowed(row) then
            if not delivery.needed(row.issue_date, row.action) then return finish(row) end
            local source = cfg("content_source", "auto")
            if source ~= "html" and prepare(row, row.body) then return end
            local rss = resolve_feeds()
            if source == "rss" and rss == "" then return retry(row, "未配置 RSS") end
            return fetch(row, (source == "html" or rss == "") and "html" or "rss")
        end
    end
end

local function tick()
    sync()
    init()
    local trigger = cfg("manual_trigger", false)
    if not trigger and trigger_state ~= false then
        exec("DELETE FROM " .. inbox .. " WHERE slot='manual'")
        trigger_state = false
    end
    if not cfg("enabled", true) then return end
    local today, minute = clock()
    local start, deadline = window()
    if cleanup_date ~= today then
        exec("DELETE FROM " .. inbox .. " WHERE slot<>'manual' AND issue_date<>?", {today})
        delivery.cleanup()
        cleanup_date = today
    end
    if trigger and not trigger_state then
        local action = cfg("manual_action", "check")
        local date = action == "preview" and cfg("manual_date", today) or today
        if (action == "preview" or action == "check" or action == "force")
            and date:match("^%d%d%d%d%-%d%d%-%d%d$") then
            insert("manual", date, action, "", false)
        else
            jn.log.warn("[juya] 手动操作或预览日期格式错误")
        end
        trigger_state = true
    end
    if minute >= start and minute < deadline and (not active() or cfg("fallback_enabled", true))
        and delivery.needed(today, "auto") then
        insert("auto", today, "auto", "", false)
    end
    pump()
end

function on_cronjob()
    if not cfg("enabled", true) then return end
    init()
    local today = clock()
    insert("cron", today, "check", "", false)
    wake()
end

function on_timer_response(_, ctx)
    local task = pump
    if ctx.action == "tick" then
        jn.timer.after(30, {action = "tick"})
        task = tick
    elseif ctx.action == "pump" then scheduled = false
    else return end
    local ok, err = pcall(task)
    if not ok then jn.log.error("[juya] 调度失败 " .. tostring(err)) end
end

jn.timer.after(1, {action = "tick"})
