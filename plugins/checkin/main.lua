-- ====================================================================
-- JuanNiang-Neo 签到插件
-- ====================================================================
-- 命令:
--   /qd    — 每日签到，随机获得 1-10 分
--   /rank  — 查看积分排名（前十名）
-- ====================================================================

local jn = require("jn")

-- --------------------------------------------------------------------
-- 辅助函数：解析 "min-max" 形式的积分范围
-- --------------------------------------------------------------------
local function parse_range(str, default_min, default_max)
    local min, max = tostring(str):match("^(%d+)%s*[-~]%s*(%d+)$")
    if min and max then
        min, max = tonumber(min), tonumber(max)
        if min and max and min <= max then
            return min, max
        end
    end
    return default_min, default_max
end

-- --------------------------------------------------------------------
-- 辅助函数：根据 event 回复消息
-- --------------------------------------------------------------------
local function reply(event, text)
    if event.message_type == "group" then
        jn.onebot11.send_group_msg(event.group_id, text)
    else
        jn.onebot11.send_private_msg(event.user_id, text)
    end
end

-- --------------------------------------------------------------------
-- 辅助函数：字符串去首尾空白 & 规范化 QQ 号键（避免 Lua 5.1 科学计数法歧义）
-- --------------------------------------------------------------------
local function trim(s)
    if s == nil then return "" end
    return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function norm_uid(uid)
    local n = tonumber(uid)
    if not n then return trim(uid) end
    return string.format("%.0f", n)
end

-- --------------------------------------------------------------------
-- 辅助函数：榜单名称模式（OneBot11 / go-cqhttp: nickname vs card）
-- --------------------------------------------------------------------
local MEMBER_CACHE_TTL = 60
local member_cache = {}

local function parse_rank_name_mode(raw)
    local v = trim(raw):lower()
    if v == "card" or v == "group_card" or v == "remark" or v == "群名片" or v == "名片" or v == "true" or v == "1" then
        return "card"
    end
    return "nickname"
end

local function pick_display_name(mode, card, nickname, fallback)
    local c = trim(card)
    local n = trim(nickname)
    if mode == "card" then
        if c ~= "" then return c end
        if n ~= "" then return n end
    else
        if n ~= "" then return n end
        if c ~= "" then return c end
    end
    return trim(fallback)
end

local function upsert_member_cache(group_id, uid, nickname, card)
    local gid = tonumber(group_id) or 0
    if gid <= 0 then return end
    local entry = member_cache[norm_uid(gid)]
    if type(entry) ~= "table" or type(entry.members) ~= "table" then return end
    local k = norm_uid(uid)
    if k == "" then return end
    entry.members[k] = {
        nickname = trim(nickname),
        card = trim(card),
    }
end

local function get_group_member_map(group_id)
    local gid = tonumber(group_id) or 0
    if gid <= 0 then return nil end
    local gid_key = norm_uid(gid)
    local now = os.time()
    local cached = member_cache[gid_key]
    if type(cached) == "table" and type(cached.members) == "table" and (now - (cached.ts or 0)) < MEMBER_CACHE_TTL then
        return cached.members
    end
    local list, err = jn.onebot11.get_group_member_list(gid)
    if type(list) ~= "table" or #list == 0 then
        if err then
            jn.log.warn("签到插件：获取群成员列表失败，改用逐成员查询/历史昵称兜底: " .. tostring(err))
        end
        return nil
    end
    local map = {}
    for _, m in ipairs(list) do
        if type(m) == "table" then
            local k = norm_uid(m.user_id)
            if k ~= "" then
                map[k] = {
                    nickname = trim(m.nickname),
                    card = trim(m.card),
                }
            end
        end
    end
    member_cache[gid_key] = { ts = now, members = map }
    return map
end

-- --------------------------------------------------------------------
-- 辅助函数：获取用户显示名称（签到入库优先保留原昵称，实时刷新成员缓存）
-- --------------------------------------------------------------------
local function get_user_name(event)
    local sender = type(event.sender) == "table" and event.sender or nil
    if event.message_type == "group" then
        local info = jn.onebot11.get_group_member_info(event.group_id, event.user_id)
        if type(info) == "table" then
            upsert_member_cache(event.group_id, event.user_id, info.nickname, info.card)
            local name = pick_display_name("nickname", info.card, info.nickname, "")
            if name ~= "" then return name end
        end
        if sender then
            local name = pick_display_name("nickname", sender.card, sender.nickname, "")
            if name ~= "" then return name end
        end
        return norm_uid(event.user_id)
    end
    if sender and trim(sender.nickname) ~= "" then
        return trim(sender.nickname)
    end
    local sinfo = jn.onebot11.get_stranger_info(event.user_id)
    if type(sinfo) == "table" and trim(sinfo.nickname) ~= "" then
        return trim(sinfo.nickname)
    end
    return norm_uid(event.user_id)
end

-- --------------------------------------------------------------------
-- 辅助函数：按配置模式解析榜单用户展示名（原昵称 vs 群名片）
-- --------------------------------------------------------------------
local function resolve_rank_name(group_id, mode, row, member_map, rpc_state)
    local uid_raw = row["user_id"]
    local uid_num = tonumber(uid_raw)
    local uid_key = norm_uid(uid_raw)
    local db_name = trim(row["user_name"])
    local fallback = db_name ~= "" and db_name or uid_key

    if group_id > 0 and uid_num and uid_key ~= "" then
        local cached = member_map and member_map[uid_key]
        if type(cached) == "table" then
            local picked = pick_display_name(mode, cached.card, cached.nickname, "")
            if picked ~= "" then return picked end
        elseif rpc_state.member_failures < 2 then
            local info = jn.onebot11.get_group_member_info(group_id, uid_num)
            if type(info) == "table" and (trim(info.nickname) ~= "" or trim(info.card) ~= "") then
                upsert_member_cache(group_id, uid_num, info.nickname, info.card)
                local picked = pick_display_name(mode, info.card, info.nickname, "")
                if picked ~= "" then return picked end
            else
                rpc_state.member_failures = rpc_state.member_failures + 1
            end
        end
    end

    if (mode == "nickname" or db_name == "") and uid_num and rpc_state.stranger_failures < 2 then
        local sinfo = jn.onebot11.get_stranger_info(uid_num)
        if type(sinfo) == "table" and trim(sinfo.nickname) ~= "" then
            return trim(sinfo.nickname)
        else
            rpc_state.stranger_failures = rpc_state.stranger_failures + 1
        end
    end

    return fallback
end

-- --------------------------------------------------------------------
-- 辅助函数：获取今日日期 (YYYY-MM-DD)
-- --------------------------------------------------------------------
local function today()
    return os.date("%Y-%m-%d")
end

-- --------------------------------------------------------------------
-- 金句池：quotes.txt 为权威来源，加载时读入并整体覆盖 Redis
-- --------------------------------------------------------------------

-- 内置兜底（quotes.txt 缺失或为空时使用）
local FALLBACK_QUOTES = {
    "今天也是充满希望的一天！",
    "努力不一定会成功，但不努力一定很轻松——开个玩笑，还是要加油！",
    "生活不止眼前的苟且，还有明天的苟且。",
    "每一天都是新的一天，今天也要元气满满！",
    "人生没有白走的路，每一步都算数。",
}

-- 从 quotes.txt 加载金句池：跳过空行与 # 注释，按内容去重
local function load_quotes()
    local lines, err = jn.file.read_lines("quotes.txt")
    if not lines then
        jn.log.warn("签到插件：金句文件读取失败，使用内置兜底: " .. tostring(err))
        return FALLBACK_QUOTES
    end
    local out, seen = {}, {}
    for _, line in ipairs(lines) do
        local s = line:gsub("^%s+", ""):gsub("%s+$", "")
        if s ~= "" and s:sub(1, 1) ~= "#" and not seen[s] then
            seen[s] = true
            out[#out + 1] = s
        end
    end
    if #out == 0 then
        jn.log.warn("签到插件：金句文件为空，使用内置兜底")
        return FALLBACK_QUOTES
    end
    return out
end

local QUOTES = load_quotes()

-- 加载时整体覆盖写入 Redis（幂等：固定 key + SET 覆盖，不依赖 exists 判断）。
-- 必须包一层 map：引擎的 cache.get 固定反序列化为 map[string]any，
-- 裸数组经 Redis 往返后读不回来（set 成功但 get 恒为 nil）。
local ok, err = jn.cache.set("quotes", { items = QUOTES })
if not ok then
    jn.log.warn("签到插件：金句写入 Redis 失败，改用内存副本: " .. tostring(err))
end

-- --------------------------------------------------------------------
-- 辅助函数：获取一句金句
-- --------------------------------------------------------------------
local function get_quote()
    local pool = QUOTES
    local cached = jn.cache.get("quotes")
    if type(cached) == "table" and type(cached.items) == "table" and #cached.items > 0 then
        pool = cached.items
    end
    if #pool == 0 then
        return nil
    end
    return pool[math.random(#pool)]
end

-- --------------------------------------------------------------------
-- 初始化数据库表
-- --------------------------------------------------------------------
local function init_db()
    local sql = [[
        CREATE TABLE IF NOT EXISTS pluggin_checkin_records (
            id SERIAL PRIMARY KEY,
            user_id BIGINT NOT NULL,
            group_id BIGINT NOT NULL DEFAULT 0,
            user_name TEXT DEFAULT '',
            score INTEGER DEFAULT 0,
            check_date TEXT NOT NULL,
            created_at TEXT DEFAULT ''
        )
    ]]
    local _, err = jn.database.exec(sql)
    if err then
        jn.log.error("签到插件：初始化数据库失败: " .. err)
    end
end

-- --------------------------------------------------------------------
-- 检查今日是否已签到
-- --------------------------------------------------------------------
local function has_checked_in(user_id, group_id)
    local sql = [[
        SELECT id FROM pluggin_checkin_records
        WHERE user_id = ? AND group_id = ? AND check_date = ?
        LIMIT 1
    ]]
    local rows, err = jn.database.query(sql, { user_id, group_id, today() })
    if err then
        jn.log.error("签到插件：查询签到记录失败: " .. err)
        return nil
    end
    return rows and #rows > 0
end

-- --------------------------------------------------------------------
-- 执行签到
-- --------------------------------------------------------------------
local function do_checkin(user_id, group_id, user_name)
    local min, max = parse_range(jn.config.get("score_range"), 1, 10)
    local score = math.random(min, max)
    local date = today()
    local sql = [[
        INSERT INTO pluggin_checkin_records (user_id, group_id, user_name, score, check_date, created_at)
        VALUES (?, ?, ?, ?, ?, ?)
    ]]
    local _, err = jn.database.exec(sql, { user_id, group_id, user_name, score, date, os.date("%Y-%m-%d %H:%M:%S") })
    if err then
        jn.log.error("签到插件：签到失败: " .. err)
        return nil, err
    end
    return score, nil
end

-- --------------------------------------------------------------------
-- 获取用户总积分
-- --------------------------------------------------------------------
local function get_user_score(user_id, group_id)
    local sql = [[
        SELECT COALESCE(SUM(score), 0) AS total FROM pluggin_checkin_records
        WHERE user_id = ? AND group_id = ?
    ]]
    local rows, err = jn.database.query(sql, { user_id, group_id })
    if err then
        jn.log.error("签到插件：查询积分失败: " .. err)
        return 0
    end
    if rows and #rows > 0 then
        local val = rows[1]["total"]
        if val then
            return tonumber(val) or 0
        end
    end
    return 0
end

-- --------------------------------------------------------------------
-- 命令: /qd —— 签到
-- --------------------------------------------------------------------
jn.command.register("qd", function(args, event)
    local user_id = event.user_id
    local group_id = event.group_id or 0

    -- 检查今日是否已签到
    local checked = has_checked_in(user_id, group_id)
    if checked == nil then
        reply(event, "签到查询出错，请稍后再试~")
        return true
    end
    if checked then
        reply(event, "你今天已经签到过了，明天再来吧~")
        return true
    end

    -- 获取用户名称
    local user_name = get_user_name(event)

    -- 执行签到
    local score, err = do_checkin(user_id, group_id, user_name)
    if err then
        reply(event, "签到失败，请稍后再试~")
        return true
    end

    -- 获取总积分
    local total = get_user_score(user_id, group_id)

    -- 构造回复
    local lines = {
        string.format("签到成功！%s", user_name),
        string.format("本次获得 +%d 分 | 累计 %d 分", score, total),
    }
    -- 是否附带每日金句（句子池为空时整段跳过，不追加空行）
    if jn.config.get("enable_quote") then
        local quote = get_quote()
        if quote then
            lines[#lines + 1] = ""
            lines[#lines + 1] = quote
        end
    end
    reply(event, table.concat(lines, "\n"))
    return true
end, {
    description = "每日签到，随机获得 1-10 积分",
    usage = "/qd",
})

-- --------------------------------------------------------------------
-- 命令: /rank —— 查看排名（前十名）
-- --------------------------------------------------------------------
jn.command.register("rank", function(args, event)
    local group_id = event.group_id or 0

    local rank_limit = tonumber(jn.config.get("rank_limit")) or 10

    -- 仅按 user_id 分组（旧写法 GROUP BY user_id, user_name 会把改过名的
    -- 用户拆成多行、积分被分散，导致其掉出榜单）；
    -- 显示名取自该用户最近一条签到记录，消除改名对排行信息的影响。
    -- 子查询内 group_id 用绑定参数而非引用外层 r1.group_id：
    -- Postgres 要求相关子查询引用的外层列必须出现在 GROUP BY 中（42803）
    local sql = [[
        SELECT user_id,
               (SELECT user_name FROM pluggin_checkin_records r2
                WHERE r2.user_id = r1.user_id AND r2.group_id = ?
                ORDER BY id DESC
                LIMIT 1) AS user_name,
               COALESCE(SUM(score), 0) AS total,
               COUNT(*) AS check_days
        FROM pluggin_checkin_records r1
        WHERE group_id = ?
        GROUP BY user_id
        ORDER BY total DESC
        LIMIT ?
    ]]
    local rows, err = jn.database.query(sql, { group_id, group_id, rank_limit })
    if err then
        jn.log.error("签到插件：查询排名失败: " .. err)
        reply(event, "查询排名失败，请稍后再试~")
        return true
    end

    if not rows or #rows == 0 then
        reply(event, "暂无签到记录，快来签到吧~")
        return true
    end

    local name_mode = (group_id > 0) and parse_rank_name_mode(jn.config.get("rank_name_mode")) or "nickname"
    local member_map = get_group_member_map(group_id)
    local rpc_state = { member_failures = 0, stranger_failures = 0 }

    local lines = {string.format("签到排行榜 (Top %d):", rank_limit)}
    local medals = { "🥇", "🥈", "🥉" }
    for i, row in ipairs(rows) do
        local medal = medals[i] or string.format("%d.", i)
        local name = resolve_rank_name(group_id, name_mode, row, member_map, rpc_state)
        local total = tonumber(row["total"]) or 0
        local days = tonumber(row["check_days"]) or 0
        lines[#lines + 1] = string.format("%s %s — %d 分 (%d 天)", medal, name, total, days)
    end

    reply(event, table.concat(lines, "\n"))
    return true
end, {
    description = "查看签到积分排行榜（前十名）",
    usage = "/rank",
})

-- --------------------------------------------------------------------
-- on_message 兜底
-- --------------------------------------------------------------------
function on_message(event)
    return false, false  -- consumed, skip_reply
end

-- 初始化
init_db()
jn.log.info("签到插件已加载")
