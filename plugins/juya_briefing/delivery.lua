-- 一份发送计划对应一个目标。记录下一片和纯文本进度，重载后从断点继续。
return function(jn, cfg, render, exec, query)
local M = {}
local jobs = "pluggin_juya_briefing_delivery"

function M.init()
    exec("CREATE TABLE IF NOT EXISTS " .. jobs .. [[ (
        job TEXT PRIMARY KEY, issue_date TEXT NOT NULL, target_id TEXT NOT NULL,
        kind TEXT NOT NULL, state TEXT NOT NULL, payload TEXT NOT NULL,
        retry_at BIGINT NOT NULL, created BIGINT NOT NULL, reason TEXT NOT NULL
    )]])
    exec("UPDATE " .. jobs .. " SET state='unknown',reason='发送中断' WHERE state='sending'")
end

function M.cleanup()
    exec("DELETE FROM " .. jobs .. " WHERE created < ?", {os.time() - 7 * 86400})
end

local function get_targets()
    local raw = jn.config.get("target_groups")
    local list, seen = {}, {}
    local function push(v)
        local id = tonumber(v)
        if id and id > 0 and id % 1 == 0 and not seen[id] then
            seen[id] = true
            list[#list + 1] = id
        end
    end
    if type(raw) == "table" then
        for _, v in ipairs(raw) do push(v) end
    elseif type(raw) == "string" and raw ~= "" then
        for item in raw:gmatch("[^,%s]+") do push(item) end
    end
    if #list == 0 then push(jn.config.get("target_group")) end
    if cfg("target_type", "group") == "private" then return {list[1]} end
    return list
end


local function target_list(action)
    if action == "preview" then
        local user = cfg("preview_user", 0)
        return "preview", user > 0 and {user} or {}
    end
    local kind = cfg("target_type", "group")
    if kind ~= "private" and kind ~= "group" then error("target_type 仅支持 group 或 private") end
    return kind, get_targets()
end

local function pending(date, action)
    local kind, ids = target_list(action)
    if #ids == 0 and action ~= "auto" then jn.log.warn("[juya] 未配置手动操作的发送目标") end
    local missing = {}
    for _, id in ipairs(ids) do
        local key = date .. ":" .. kind .. ":" .. id
        local force = action == "force" or action == "preview"
        local legacy_key = "sent:" .. date .. ":" .. id
        local row = query("SELECT state,payload FROM " .. jobs .. " WHERE job=?", {key})[1]
        local legacy = not row and not force and kind == "group" and jn.cache
            and (jn.cache.get(legacy_key) ~= nil or jn.cache.exists(legacy_key) == 1)
        if force or (not legacy and not row) then
            missing[#missing + 1] = {key = key, id = id, kind = kind}
        elseif action == "check" and row and row.state == "failed" then
            local job = jn.json.decode(row.payload)
            job.manual, job.attempts = true, 0
            exec("UPDATE " .. jobs .. " SET state='ready',retry_at=0,payload=? WHERE job=?",
                {jn.json.encode(job), key})
        end
    end
    return missing
end

function M.needed(date, action)
    return #pending(date, action) > 0
end

function M.enqueue(date, action, plan)
    local payload = jn.json.encode({plan = plan, part = 1, chunk = 1, attempts = 0,
        mode = plan.forward and "forward" or "text", manual = action ~= "auto"})
    for _, t in ipairs(pending(date, action)) do
        exec("INSERT INTO " .. jobs .. [[ (job,issue_date,target_id,kind,state,payload,retry_at,created,reason)
            VALUES (?,?,?,?,'ready',?,0,?,'') ON CONFLICT(job) DO UPDATE SET
            payload=excluded.payload,created=excluded.created,state='ready',retry_at=0,reason='']],
            {t.key, date, tostring(t.id), t.kind, payload, os.time()})
    end
end

local function attempt(row, job)
    local part = job.plan.parts[job.part]
    local prefix = row.kind == "group" and "send_group_" or "send_private_"
    local id, ok, err = tonumber(row.target_id)
    if job.mode == "text" then
        local chunks = render.chunks(part)
        ok, err = jn.onebot11[prefix .. "msg_sync"](id, chunks[job.chunk])
        if ok and job.chunk < #chunks then
            job.chunk, job.attempts = job.chunk + 1, 0
            return "ready", ""
        end
    else
        local nodes = render.forward(job.plan, part, job.mode == "plain")
        ok, err = jn.onebot11[prefix .. "forward_msg_sync"](id, nodes)
    end
    if ok then
        job.part, job.chunk, job.attempts = job.part + 1, 1, 0
        job.mode = job.plan.forward and "forward" or "text"
        return job.part > #job.plan.parts and "sent" or "ready", ""
    end
    local reason = tostring(err or "未收到成功回执")
    local lower = reason:lower()
    if not err or lower:find("timeout") or lower:find("timed out") or lower:find("deadline exceeded")
        or reason:find("超时") then return "unknown", reason end
    if job.mode ~= "text" then
        local rich = job.plan.fold
        for _, n in ipairs(part) do rich = rich or (n.images and #n.images > 0) end
        job.mode = job.mode == "forward" and rich and "plain" or "text"
        return "ready", reason
    end
    job.attempts = job.attempts + 1
    return job.attempts >= 4 and "failed" or "retry", reason
end

-- 定时器每次只提交一片。已移除的群和过期任务不再投递。
function M.step(today, expired)
    local rows = query("SELECT job,issue_date,target_id,kind,payload FROM " .. jobs ..
        " WHERE state IN ('ready','retry') AND retry_at<=? ORDER BY retry_at,job LIMIT 1", {os.time()})
    for _, row in ipairs(rows) do
        local job = jn.json.decode(row.payload)
        local kind, ids = target_list(row.kind == "preview" and "preview" or "auto")
        local current = false
        for _, id in ipairs(ids) do
            if kind == row.kind and id == tonumber(row.target_id) then current = true end
        end
        if not current or (row.kind ~= "preview" and row.issue_date ~= today)
            or (expired and not job.manual and job.part == 1 and job.chunk == 1) then
            exec("UPDATE " .. jobs .. " SET state='failed',reason='目标已移除或已过期' WHERE job=?", {row.job})
            return true
        elseif exec("UPDATE " .. jobs .. " SET state='sending' WHERE job=? AND state IN ('ready','retry')", {row.job}) == 1 then
            local label = string.format("[juya] %s %s %d/%d 文本片 %d", row.job, job.mode, job.part, #job.plan.parts, job.chunk)
            local ok, status, reason = pcall(attempt, row, job)
            if not ok then status, reason = "unknown", tostring(status) end
            local due = status == "retry" and os.time() + 30 * 2 ^ (job.attempts - 1) or 0
            local payload = status == "sent" and "" or jn.json.encode(job)
            exec("UPDATE " .. jobs .. " SET state=?,payload=?,retry_at=?,reason=? WHERE job=?",
                {status, payload, due, reason, row.job})
            if status == "sent" and row.kind == "group" and jn.cache then
                jn.cache.set("sent:" .. today .. ":" .. row.target_id, {ts = os.time()}, 7 * 86400)
            end
            if reason ~= "" then jn.log.warn(label .. " " .. status .. " " .. reason)
            else jn.log.info(label .. " " .. status) end
            return true
        end
    end
    return false
end

return M
end
