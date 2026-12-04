-- ====================================================================
-- repo-intro 多平台代码仓库 / Issue / PR / 目录 / 代码总结插件
-- --------------------------------------------------------------------
-- 支持：GitHub、Gitee、GitCode、AtomGit、GitLab（含自建列表）、
--       Gitea（含 Codeberg 与自建/白名单）。
-- 资源粒度：仓库主页 / Issue / PR(MR) / 目录(Tree) / 代码文件(Blob)。
-- T2I 卡片：仓库主页 / 目录 / 代码共用仓库卡；Issue 与 PR 使用各自专属卡。
-- ====================================================================

local jn = require("jn")

---@diagnostic disable: undefined-global

do
    local ok, err = pcall(function()
        local old_path = package and package.path or ""
        if package then package.path = "data/pluggins/repo-intro/?.lua;" .. tostring(old_path or "") end
    end)
    if not ok and jn.log and jn.log.warn then
        jn.log.warn("[repo-intro] 设置 package.path 失败: " .. tostring(err))
    end
end

local common = require("common")(jn)
local forges = require("forges")(jn, common)

local cfg_bool = common.cfg_bool
local cfg_num = common.cfg_num
local cfg_string = common.cfg_string
local trim = common.trim
local truncate = common.truncate

local TABLE_REPO_HISTORY = "pluggin_repo_intro_history"

local function init_db()
    if type(jn.database) ~= "table" or type(jn.database.exec) ~= "function" then return end
    local sql = [[
        CREATE TABLE IF NOT EXISTS ]] .. TABLE_REPO_HISTORY .. [[ (
            id BIGSERIAL PRIMARY KEY,
            group_id BIGINT NOT NULL DEFAULT 0,
            repo_key TEXT NOT NULL,
            kind TEXT NOT NULL DEFAULT 'github',
            name TEXT NOT NULL DEFAULT '',
            url TEXT NOT NULL DEFAULT '',
            title TEXT NOT NULL DEFAULT '',
            desc_cn TEXT NOT NULL DEFAULT '',
            summary TEXT NOT NULL DEFAULT '',
            card_text TEXT NOT NULL DEFAULT '',
            images_json TEXT NOT NULL DEFAULT '[]',
            created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
        );
        CREATE INDEX IF NOT EXISTS idx_prih_key_grp ON ]] .. TABLE_REPO_HISTORY .. [[ (repo_key, group_id, created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_prih_created ON ]] .. TABLE_REPO_HISTORY .. [[ (created_at);
    ]]
    local _, err = jn.database.exec(sql)
    if err then
        jn.log.warn("[repo-intro] 初始化历史持久化表失败: " .. tostring(err))
    end
end

local function history_repo_key(entry)
    local owner = tostring(entry.owner or "")
    local repo = tostring(entry.repo or "")
    local slug = (owner ~= "" and repo ~= "") and (owner .. "/" .. repo) or tostring(entry.key or "")
    local sk = tostring(entry.sub_kind or "repo")
    if sk == "issue" and entry.issue_num then
        return (slug .. "#issue:" .. tostring(entry.issue_num)):lower()
    elseif sk == "pr" and entry.pr_num then
        return (slug .. "#pr:" .. tostring(entry.pr_num)):lower()
    end
    return slug:lower()
end

local function persist_repo_history(gid, entry, text, images)
    if type(jn.database) ~= "table" or type(jn.database.exec) ~= "function" then return end
    if not entry or trim(text) == "" then return end
    local rkey = history_repo_key(entry)
    local kind = tostring(entry.kind or "github")
    local url = tostring(entry.url or "")
    local name = tostring((entry.meta and entry.meta.name) or (tostring(entry.owner or "") .. "/" .. tostring(entry.repo or "")))
    local llm = type(entry.llm) == "table" and entry.llm or {}
    local title = tostring(llm.title or "")
    local desc_cn = tostring(llm.desc_cn or "")
    local summary = tostring(llm.summary or "")
    if rkey == "" then return end
    local img_json = jn.json.encode(images or {}) or "[]"
    pcall(jn.database.exec,
        "DELETE FROM " .. TABLE_REPO_HISTORY .. " WHERE group_id = ? AND repo_key = ?",
        { gid or 0, rkey })
    local _, err = jn.database.exec(
        "INSERT INTO " .. TABLE_REPO_HISTORY ..
        " (group_id, repo_key, kind, name, url, title, desc_cn, summary, card_text, images_json, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NOW())",
        { gid or 0, rkey, kind, name, url, title, desc_cn, summary, tostring(text), img_json })
    if err then
        jn.log.warn("[repo-intro] 写入仓库历史持久化失败: " .. tostring(err))
    end
end

init_db()

-- --------------------------------------------------------------------
-- 缓存读写（升级前缀至 intro:v7: 避免旧仓库/模型混合缓存污染）
-- --------------------------------------------------------------------
local function repo_cache_key(e)
    return "intro:v7:" .. e.key
end

local function repo_cache_get(e)
    local v = jn.cache.get(repo_cache_key(e))
    if type(v) ~= "table" then return nil end
    if cfg_bool("card_enabled", true) and (v.card_url == nil or v.card_url == "") then return nil end
    if (v.title == nil or v.title == "") and (v.summary == nil or v.summary == "") then return nil end
    return v
end

local function repo_cache_set(e, content)
    if type(content) ~= "table" then return end
    if (content.title == nil or content.title == "") and (content.summary == nil or content.summary == "") then return end
    jn.cache.set(repo_cache_key(e), content, cfg_num("cache_ttl", 604800))
end

-- --------------------------------------------------------------------
-- README 关键架构/benchmark 图提取（仅用于仓库主页 subtype == "repo"）
-- --------------------------------------------------------------------
local function url_encode_img(str)
    return (tostring(str or ""):gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function is_badge_or_avatar(u, alt_text)
    local low = tostring(u or ""):lower()
    local path = low:gsub("%?.*$", "")
    local fname = path:match("([^/]+)$") or path
    if low:find("shields%.io") or low:find("badgen%.net") or low:find("badge")
        or low:find("avatar") or low:find("favicon") or low:find("star%-history")
        or low:find("trendshift") or low:find("contrib%.rocks") or low:find("opencollective%.com")
        or low:find("%.svg") or low:find("%.ico") then
        return true
    end
    if fname:match("^icon[%d_%-]*%.") or fname:match("^logo[%d_%-]*%.")
        or fname:match("^banner[%d_%-]*%.")
        or path:find("/icon/", 1, true) or path:find("/icons/", 1, true)
        or path:find("/logo/", 1, true) or path:find("/logos/", 1, true)
        or path:find("/avatars/", 1, true) then
        return true
    end
    local alt = tostring(alt_text or ""):lower()
    if alt ~= "" and (alt == "logo" or alt == "icon" or alt == "avatar" or alt == "badge"
        or alt:find("图标", 1, true) or alt:find("头像", 1, true) or alt:find("徽章", 1, true)) then
        return true
    end
    return false
end

local function is_small_img_tag(tag)
    local w = tag:match('[wW][iI][dD][tT][hH]%s*=%s*"?(%d+)"?')
    local h = tag:match('[hH][eE][iI][gG][hH][tT]%s*=%s*"?(%d+)"?')
    local wn, hn = tonumber(w), tonumber(h)
    if (wn and wn > 0 and wn <= 200) or (hn and hn > 0 and hn <= 200) then
        return true
    end
    return false
end

local function is_relevant_diagram_reply(desc)
    local raw = trim(desc)
    if raw == "" then return false end
    local low = raw:lower()
    -- 首句明确否定或说明“非架构图/结构图”时直接排除，防止复述提问词触发误匹配
    if raw:match("^否") or raw:match("^不是") or raw:match("^并非")
        or low:match("^no[%s,%.!:：]") or low:match("^not%s")
        or raw:find("不是架构", 1, true) or raw:find("并非架构", 1, true)
        or raw:find("不是结构", 1, true) or raw:find("并非结构", 1, true)
        or raw:find("不是流程", 1, true) or raw:find("并非流程", 1, true)
        or raw:find("不是图表", 1, true) or raw:find("并非图表", 1, true) then
        return false
    end
    if low:find("logo", 1, true) or low:find("标志", 1, true) or low:find("商标", 1, true)
        or low:find("图标", 1, true) or low:find("icon", 1, true)
        or low:find("头像", 1, true) or low:find("avatar", 1, true) then
        return false
    end
    return raw:find("架构", 1, true) ~= nil or raw:find("结构", 1, true) ~= nil
        or raw:find("流程", 1, true) ~= nil or low:find("benchmark", 1, true) ~= nil
        or raw:find("图表", 1, true) ~= nil or low:find("diagram", 1, true) ~= nil
        or low:find("chart", 1, true) ~= nil
end

local function collect_readme_images(e)
    if e.subtype ~= "repo" then return {} end
    local limit = cfg_num("key_image_count", 2)
    if limit <= 0 or not e.readme or e.readme == "" then return {} end

    local candidates, seen = {}, {}
    local function push_img(u, alt_text)
        if not u or u == "" or not u:match("^https?://") then return end
        if is_badge_or_avatar(u, alt_text) then return end
        if not seen[u] then
            seen[u] = true
            candidates[#candidates + 1] = u
        end
    end

    for alt, u in e.readme:gmatch("!%[([^%]]*)%]%(([^%s%)]+)") do push_img(u, alt) end
    for tag in e.readme:gmatch("<[iI][mM][gG][^>]+>") do
        if not is_small_img_tag(tag) then
            local src = tag:match('[sS][rR][cC]%s*=%s*"([^"]+)"') or tag:match("[sS][rR][cC]%s*=%s*'([^']+)'")
            local alt = tag:match('[aA][lL][tT]%s*=%s*"([^"]*)"') or tag:match("[aA][lL][tT]%s*=%s*'([^']*)'")
            if src then push_img(src, alt) end
        end
    end

    local chosen = {}
    local use_vision = jn.llm and jn.llm.vision_url
    for _, u in ipairs(candidates) do
        if #chosen >= limit then break end
        if use_vision then
            local desc = ""
            local ok, v = pcall(function()
                return jn.llm.vision_url("", u, "这张图是系统架构图、结构图、流程图或 benchmark 性能图表吗？如果是项目 Logo、图标、头像或徽章请回答“否”。只回答：是/否 + 一句话说明。")
            end)
            if ok then desc = v end
            if is_relevant_diagram_reply(desc) then chosen[#chosen + 1] = u end
        else
            local low = u:lower()
            if low:find("bench", 1, true) or low:find("arch", 1, true)
                or low:find("figure", 1, true) or low:find("eval", 1, true) then
                chosen[#chosen + 1] = u
            end
        end
    end

    local proxy = cfg_string("key_image_proxy", "https://wsrv.nl/?url=")
    local out = {}
    for _, u in ipairs(chosen) do
        out[#out + 1] = (proxy ~= "" and (proxy .. url_encode_img(u))) or u
    end
    return out
end

local card = require("card")(jn, common, {
    collect_readme_images = collect_readme_images,
    repo_cache_set = repo_cache_set,
    persist_repo_history = persist_repo_history,
})

-- --------------------------------------------------------------------
-- 附带文本与 LLM 提示词组装
-- --------------------------------------------------------------------
local function context_text_for(raw)
    if not cfg_bool("use_context_text", true) or not raw or raw == "" then return "" end
    local s = raw:gsub("%[[^%]]*%]%(%s*[^%)]*%s*%)", " "):gsub("https?://[^%s%)%]%>]+", " ")
    s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if #s < 9 then return "" end
    if #s > 2000 then return s:sub(1, 2000) end
    return s
end

local function llm_system_prompt()
    local min_c = tostring(cfg_num("summary_min_chars", 50))
    local max_c = tostring(cfg_num("summary_max_chars", 500))
    local p = [[你是中文开源技术社区信息总结助手。请针对输入的每个代码托管资源（仓库主页 / Issue / PR(MR) / 目录 / 代码文件）用简体中文提炼最核心的技术价值与事实，禁止编造不存在的文件名、指标或结论，严禁输出“未提及/未知”等套话。
严格按资源类型侧重总结：
1. repo（仓库主页）：
   - desc_cn: 将官方描述准确译为一句自然流畅的简体中文（≤80字）。
   - summary: 归档该项目的核心定位、关键特性、架构/技术栈及适用场景（__MIN__~__MAX__字）。
2. issue：
   - title: 用一句中文准确概括该 Issue 讨论的核心问题或需求（≤50字）。
   - summary: 说明报错/需求背景、关键复现/讨论观点及当前处理进度或结论（__MIN__~__MAX__字）。
3. pr（Pull Request / Merge Request）：
   - title: 用一句中文准确概括该 PR/MR 的核心改动（≤50字）。
   - summary: 说明变更动机、主要修改模块与改动效果/兼容影响（__MIN__~__MAX__字）。
4. tree（目录结构）：
   - desc_cn: 一句话说明该目录在项目中的职责定位（≤60字）。
   - summary: 基于目录文件清单归纳模块划分与核心子目录/入口文件职责（__MIN__~__MAX__字）。
5. blob（代码文件或指定行区间）：
   - desc_cn: 一句话说明该代码文件（或所选行范围）的核心职责（≤60字）。
   - summary: 分析实现逻辑、关键函数/类型职责、边界处理或潜在注意事项（__MIN__~__MAX__字）。

严格只输出 JSON（不要 markdown 代码块）：
{"repos":[{"index":1,"type":"仓库|Issue|PR|目录|代码","title":"简体中文一句话标题","desc_cn":"中文简介或职责定位","summary":"核心内容总结"}]}]]
    return p:gsub("__MIN__", min_c):gsub("__MAX__", max_c)
end

local function repo_input_for_llm(e, idx)
    local parts = { string.format("【资源 %d · 类型=%s · 平台=%s】", idx, tostring(e.subtype or "repo"), tostring(e.platform_label or e.kind)) }
    local m = e.meta or {}
    parts[#parts + 1] = "名称：" .. (m.name or (e.owner .. "/" .. e.repo))
    parts[#parts + 1] = "链接：" .. e.url
    if m.lang and m.lang ~= "" then parts[#parts + 1] = "主语言：" .. m.lang end
    if m.desc and m.desc ~= "" then parts[#parts + 1] = "官方简介：" .. m.desc end

    if e.subtype == "issue" and e.issue then
        parts[#parts + 1] = string.format("Issue #%s [%s] @%s：%s", tostring(e.item_id), e.issue.state, e.issue.author, e.issue.title)
        if e.issue.body ~= "" then parts[#parts + 1] = "正文：\n" .. e.issue.body end
        if e.comments_text and e.comments_text ~= "" then parts[#parts + 1] = "关键评论：\n" .. e.comments_text end
    elseif e.subtype == "pr" and e.pr then
        parts[#parts + 1] = string.format("PR %s [%s] @%s (%s <- %s, +%d/-%d, %d files)：%s",
            tostring(e.item_id), e.pr.state, e.pr.author, e.pr.base_branch, e.pr.head_branch,
            e.pr.additions, e.pr.deletions, e.pr.changed_files, e.pr.title)
        if e.pr.body ~= "" then parts[#parts + 1] = "PR 描述：\n" .. e.pr.body end
        if e.pr_files and #e.pr_files > 0 then parts[#parts + 1] = "涉及文件：" .. table.concat(e.pr_files, ", ") end
    elseif e.subtype == "tree" then
        parts[#parts + 1] = "目录路径：" .. (e.subpath or "/") .. " (ref=" .. (e.ref or "HEAD") .. ")"
        if e.tree_items and e.tree_items ~= "" then parts[#parts + 1] = "目录清单：\n" .. e.tree_items end
    elseif e.subtype == "blob" then
        local span = e.line_start and string.format(" (L%d-L%d)", e.line_start, e.line_end or e.line_start) or ""
        parts[#parts + 1] = "文件路径：" .. (e.subpath or "") .. span .. " (ref=" .. (e.ref or "HEAD") .. ")"
        if e.code_text and e.code_text ~= "" then parts[#parts + 1] = "代码内容：\n" .. e.code_text end
    else
        if e.readme and e.readme ~= "" then parts[#parts + 1] = "README：\n" .. e.readme end
    end
    return table.concat(parts, "\n")
end

-- --------------------------------------------------------------------
-- 串行 LLM 队列 + HTTP 异步管线
-- --------------------------------------------------------------------
local llm_ctx = {}
local LLM_QUEUE = {}
local llm_busy = false
local llm_last_req_at = 0

local function pump_llm_queue()
    if llm_busy or #LLM_QUEUE == 0 then return end
    local min_gap = math.max(0, cfg_num("llm_min_interval", 3))
    local elapsed = os.time() - llm_last_req_at
    if llm_last_req_at > 0 and elapsed < min_gap then
        local wait = min_gap - elapsed
        if jn.timer and jn.timer.after then
            llm_busy = true
            jn.timer.after(wait, { action = "llm_pump" })
            return
        end
    end

    local job = table.remove(LLM_QUEUE, 1)
    if not job then return end
    local rid = jn.llm.chat_async(job.messages, { timeout = cfg_num("llm_timeout", 60) })
    if not rid or rid == 0 then
        jn.log.warn("[repo-intro] llm.chat_async 提交失败，降级无摘要发送")
        card.compose_and_send(job.batch)
        pump_llm_queue()
        return
    end
    llm_busy = true
    llm_last_req_at = os.time()
    llm_ctx[rid] = job.batch
end

local function start_llm(batch)
    if batch.llm_started then return end
    batch.llm_started = true
    local usable = {}
    for _, i in ipairs(batch.uncached) do
        local e = batch.entries[i]
        if not e.err and (e.meta or e.issue or e.pr or e.tree_items or e.code_text) then
            usable[#usable + 1] = e
        end
    end
    if #usable == 0 then
        card.compose_and_send(batch)
        return
    end
    if not cfg_bool("enable_summary", true) or not jn.llm or not jn.llm.available() then
        batch.llm_usable = usable
        card.start_cards(batch)
        return
    end

    local parts = {}
    for idx, e in ipairs(usable) do
        parts[#parts + 1] = repo_input_for_llm(e, idx)
    end
    local ctx_note = batch.context_text and batch.context_text ~= ""
        and ("\n\n用户发送时附带补充说明：\n" .. batch.context_text) or ""
    local messages = {
        { role = "system", content = llm_system_prompt() },
        { role = "user", content = table.concat(parts, "\n\n") .. ctx_note },
    }
    batch.llm_usable = usable
    batch.llm_messages = messages
    LLM_QUEUE[#LLM_QUEUE + 1] = { batch = batch, messages = messages }
    pump_llm_queue()
end

local function check_batch(batch)
    if batch.pending <= 0 then start_llm(batch) end
end

local function proxy_for(kind)
    if kind == "github" or kind == "gitlab" or kind == "gitea" then
        return cfg_string("proxy", "")
    end
    return ""
end

function on_http_response(req_id, ctx, result, err)
    if type(ctx) ~= "table" or not ctx.batch or not ctx.stage then return end
    local batch = ctx.batch
    local e = batch.entries[ctx.idx]
    local status = result and result.status or 0
    local body = result and result.body or ""

    if e then
        forges.apply_response(e, ctx.stage, body, err, status)
        -- 若 meta 获取失败且无其他可用内容则标记错误
        if ctx.stage == "meta" and e.meta_err and e.subtype == "repo" then
            e.err = e.meta_err
            jn.log.warn("[repo-intro] 仓库元数据获取失败 url=" .. (e.url or "") .. " err=" .. tostring(e.err))
        elseif e.sub_err and (ctx.stage == "issue" or ctx.stage == "pr") then
            e.err = e.sub_err
            jn.log.warn("[repo-intro] Issue/PR 获取失败 url=" .. (e.url or "") .. " err=" .. tostring(e.err))
        end
    end
    batch.pending = batch.pending - 1
    check_batch(batch)
end

function on_timer_response(req_id, ctx, result, err)
    if type(ctx) ~= "table" then return end
    if ctx.action == "llm_pump" then
        llm_busy = false
        pump_llm_queue()
    elseif ctx.action == "llm_retry" then
        local batch = ctx.batch
        if not batch or not batch.llm_messages then
            llm_busy = false
            pump_llm_queue()
            return
        end
        local rid = jn.llm.chat_async(batch.llm_messages, { timeout = cfg_num("llm_timeout", 60) })
        if not rid or rid == 0 then
            llm_busy = false
            card.compose_and_send(batch)
            pump_llm_queue()
            return
        end
        llm_last_req_at = os.time()
        llm_ctx[rid] = batch
    elseif ctx.action == "t2i" then
        -- handled via on_t2i_response
    end
end

function on_chat_response(req_id, content, err)
    local batch = llm_ctx[req_id]
    if not batch then return end
    llm_ctx[req_id] = nil

    if err and err ~= "" then
        local tries = (batch.llm_retries or 0) + 1
        local max_r = math.max(0, cfg_num("llm_max_retries", 3))
        if tries <= max_r and batch.llm_messages and jn.timer and jn.timer.after then
            batch.llm_retries = tries
            local backoff = 3 * (2 ^ (tries - 1))
            jn.log.warn(string.format("[repo-intro] LLM 失败，%ds 后退避重试(%d/%d): %s", backoff, tries, max_r, tostring(err)))
            jn.timer.after(backoff, { action = "llm_retry", batch = batch })
            return
        end
        jn.log.warn("[repo-intro] LLM 总结失败（降级无水印、不写缓存）: " .. tostring(err))
        llm_busy = false
        card.start_cards(batch)
        pump_llm_queue()
        return
    end

    local cleaned = (content or ""):gsub("```[%w]*\n?", ""):gsub("```", "")
    local parsed = jn.json.decode(cleaned)
    local results = (type(parsed) == "table" and type(parsed.repos) == "table") and parsed.repos or {}
    local usable = batch.llm_usable or {}
    local pending_ct = {}

    for _, r in ipairs(results) do
        if type(r) == "table" and r.index then
            local idx = tonumber(r.index)
            local e = idx and usable[idx]
            if e then
                local ct = {
                    type = r.type and tostring(r.type) or "",
                    title = r.title and tostring(r.title) or "",
                    desc_cn = r.desc_cn and tostring(r.desc_cn) or "",
                    summary = r.summary and tostring(r.summary) or "",
                    subtype = e.subtype,
                    platform_key = e.platform_key,
                    platform_label = e.platform_label,
                    meta = e.meta,
                    issue = e.issue,
                    pr = e.pr,
                }
                e.llm = ct
                pending_ct[idx] = ct
            end
        end
    end

    llm_busy = false
    batch.pending_content = pending_ct
    card.start_cards(batch)
    pump_llm_queue()
end

function on_t2i_response(req_id, ctx, result, err)
    card.on_t2i_response(req_id, ctx, result, err)
end

-- --------------------------------------------------------------------
-- 消息入口
-- --------------------------------------------------------------------
local bot_qq_cache
local function is_self(event)
    if bot_qq_cache == nil then
        local info = jn.onebot11.get_login_info()
        if info and info.user_id then bot_qq_cache = tostring(info.user_id) end
    end
    return bot_qq_cache ~= nil and tostring(event.user_id) == bot_qq_cache
end

local function build_batch(all)
    local max = cfg_num("max_repos", 5)
    local entries, uncached, cached_usable = {}, {}, {}
    for _, e in ipairs(all) do
        if #entries >= max then
            jn.log.info("[repo-intro] 单条链接数超过 " .. max .. "，忽略后续")
            break
        end
        local cached = repo_cache_get(e)
        if cached then
            e.llm = cached
            e.meta = cached.meta
            e.issue = cached.issue
            e.pr = cached.pr
            e.card_url = cached.card_url
            e.done = true
            cached_usable[#cached_usable + 1] = e
        else
            local dedup = jn.cache.get("dedup:" .. e.key)
            local d = tonumber(dedup)
            if dedup and d and (os.time() - d < cfg_num("llm_timeout", 60)) then
                e.done = true
                e.skipped = true
            else
                jn.cache.set("dedup:" .. e.key, os.time(), cfg_num("llm_timeout", 60))
                e.owned_dedup = true
                uncached[#uncached + 1] = #entries + 1
            end
        end
        entries[#entries + 1] = e
    end
    return entries, uncached, cached_usable
end

function on_message(event)
    if not event then return false, false end
    if is_self(event) then return false, false end
    local raw = event.raw_message or ""
    if raw:sub(1, 1) == "/" then return false, false end
    if common.wm_own(raw) then return true, false end
    if cfg_bool("group_only", false) and event.message_type ~= "group" then return false, false end

    local parsed = forges.parse_urls(raw)
    if #parsed == 0 then return false, false end

    local entries, uncached, cached_usable = build_batch(parsed)
    if #entries == 0 then return true, false end

    local target_id = (event.group_id ~= 0 and event.group_id) or event.user_id
    local batch = {
        entries = entries,
        uncached = uncached,
        pending = 0,
        context_text = context_text_for(raw),
        target = {
            message_type = event.message_type,
            target_id = target_id,
            message_id = event.message_id,
            reply_quote = cfg_bool("reply_quote", true),
        },
    }

    if #uncached == 0 then
        -- 全部命中缓存：群内仍做敏感词脱敏卡片检查
        batch.llm_usable = cached_usable
        card.start_cards(batch)
        return true, false
    end

    local total_reqs = 0
    local to_submit = {}
    for _, idx in ipairs(uncached) do
        local e = entries[idx]
        local hdrs = forges.headers_for(e.kind)
        local pxy = proxy_for(e.kind)
        local opts = (pxy ~= "") and { proxy = pxy } or nil
        for _, r in ipairs(forges.build_requests(e)) do
            total_reqs = total_reqs + 1
            to_submit[#to_submit + 1] = { idx = idx, stage = r.stage, url = r.url, hdrs = hdrs, opts = opts }
        end
    end

    batch.pending = total_reqs
    for _, r in ipairs(to_submit) do
        local ctx = { batch = batch, idx = r.idx, stage = r.stage }
        local rid = jn.http.get_async(r.url, ctx, r.hdrs, r.opts)
        if not rid or rid == 0 then
            batch.pending = batch.pending - 1
        end
    end
    check_batch(batch)
    return true, false
end

jn.log.info("[repo-intro] 多平台代码仓库介绍插件已加载 (v2.0)")
