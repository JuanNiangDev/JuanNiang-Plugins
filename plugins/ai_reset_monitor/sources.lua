-- sources.lua — 按配置选择信源，解析重置公告与故障事件

return function(jn, common)
    local M = {}

    local RESET_KEYWORDS = {
        "reset", "quota", "rate limit", "usage limit", "limit", "banked",
        "bonus", "allowance", "credit", "replenish", "refresh", "cap",
        "double", "doubled", "rollout", "tier", "weekly", "5%-hour", "5 hour",
        "重置", "额度", "限额", "重置卡", "翻倍", "补偿", "恢复",
        "配额", "用量", "限流", "权益", "coding plan", "token plan", "usage cap", "rate%-limit",
    }

    local function has_word(text, word)
        return (" " .. text .. " "):find("[^%a]" .. word .. "[^%a]") ~= nil
    end

    function M.looks_like_reset_tweet(text, allow_short)
        local low = tostring(text or ""):lower()
        if low == "" then return false end
        if allow_short and #low <= 300 and (has_word(low, "done") or low:find("rolled out", 1, true)
            or low:find("已完成", 1, true) or low:find("搞定", 1, true)) then return true end
        for _, kw in ipairs(RESET_KEYWORDS) do
            if low:find(kw:lower(), 1, false) then
                return true
            end
        end
        return false
    end

    function M.extract_x_status_id(url_or_text)
        if not url_or_text or url_or_text == "" then return nil, nil end
        local s = tostring(url_or_text)
        local u, id = s:match("https?://[%w%.]*x%.com/([%w_]+)/status/(%d+)")
        if id then return id, "https://x.com/" .. u .. "/status/" .. id end
        u, id = s:match("https?://[%w%.]*twitter%.com/([%w_]+)/status/(%d+)")
        if id then return id, "https://x.com/" .. u .. "/status/" .. id end
        id = s:match("https?://[%w%.]*fxtwitter%.com/[%w_]+/status/(%d+)")
            or s:match("https?://[%w%.]*vxtwitter%.com/[%w_]+/status/(%d+)")
        if id then return id, "https://x.com/i/status/" .. id end
        return nil, nil
    end

    local function comp_status_badge(st)
        local low = tostring(st or ""):lower()
        if low == "operational" then return "✅正常"
        elseif low == "degraded_performance" then return "⚠️降级"
        elseif low == "partial_outage" then return "🟠部分中断"
        elseif low == "major_outage" then return "🔴严重中断"
        elseif low == "under_maintenance" then return "🔧维护中"
        end
        return tostring(st or "")
    end

    local function short_comp_name(name)
        local s = common.trim(name or "")
        s = s:gsub("%s*%([^%)]*%)$", "")
        return s
    end

    local function impact_badge(impact)
        local low = tostring(impact or ""):lower()
        if low == "critical" then return "严重"
        elseif low == "major" then return "重大"
        elseif low == "minor" then return "轻微"
        end
        return ""
    end

    local function stage_cn_short(s, is_resolved)
        if is_resolved then return "已恢复" end
        local low = tostring(s or ""):lower()
        if low:find("postmortem", 1, true) then return "已恢复"
        elseif low:find("monitoring", 1, true) then return "修复监控中"
        elseif low:find("identified", 1, true) then return "已定位原因"
        elseif low:find("investigating", 1, true) then return "排查中"
        elseif low:find("update", 1, true) then return "进展更新"
        end
        return "服务异常"
    end

    function M.format_status_components(components, max_items)
        if type(components) ~= "table" or #components == 0 then return "" end
        local list = {}
        for _, c in ipairs(components) do
            if type(c) == "table" and c.name and c.name ~= "" then
                local st = tostring(c.status or ""):lower()
                list[#list + 1] = {
                    name = short_comp_name(c.name),
                    status = st,
                    unhealthy = (st ~= "operational" and st ~= ""),
                }
            end
        end
        if #list == 0 then return "" end
        table.sort(list, function(a, b)
            if a.unhealthy ~= b.unhealthy then return a.unhealthy end
            return a.name < b.name
        end)
        local cap = max_items or 6
        local parts = {}
        for i = 1, math.min(cap, #list) do
            local item = list[i]
            parts[#parts + 1] = item.name .. " " .. comp_status_badge(item.status)
        end
        if #list > cap then
            parts[#parts + 1] = string.format("等%d项", #list)
        end
        return table.concat(parts, " ｜ ")
    end

    function M.parse_summary_components(body, affected)
        local ok, data = pcall(jn.json.decode, body)
        if not (ok and type(data) == "table" and type(data.components) == "table") then
            return nil
        end
        local matched = {}
        for _, c in ipairs(data.components) do
            if c.id and affected[c.id] then matched[#matched + 1] = c end
        end
        if #matched > 0 then return M.format_status_components(matched, 6) end
    end

    -- ----------------------------------------------------------------
    -- 官方故障详情页与 RSS 多阶段时间线解析
    -- ----------------------------------------------------------------
    local function normalize_stage_label(s)
        local low = tostring(s or ""):lower()
        if has_word(low, "resolved") or low:find("已解决", 1, true) or low:find("已恢复", 1, true) then
            return "Resolved(已恢复)"
        elseif low:find("monitoring", 1, true) or low:find("监控", 1, true) or low:find("观察", 1, true) then
            return "Monitoring(观察中)"
        elseif low:find("identified", 1, true) or low:find("已定位", 1, true) or low:find("实施修复", 1, true) then
            return "Identified(已定位)"
        elseif low:find("investigating", 1, true) or low:find("排查", 1, true) then
            return "Investigating(排查中)"
        elseif low:find("update", 1, true) or low:find("更新", 1, true) then
            return "Update(进展)"
        end
        return "Update"
    end

    local function fmt_hhmm_cst(ts, fallback_label)
        if ts and ts > 0 then
            return os.date("!%m-%d %H:%M", ts + 8 * 3600) .. " CST"
        end
        return common.trim(fallback_label or "未知时间")
    end

    function M.extract_status_timeline(raw_body, desc_raw, ref_ts, lookback_sec)
        lookback_sec = math.max(300, tonumber(lookback_sec) or 3600)
        ref_ts = (ref_ts and ref_ts > 0) and ref_ts or os.time()
        local entries, seen = {}, {}

        local function push_entry(ts, time_label, stage, text)
            local body_txt = common.clean_html(text or "")
            body_txt = common.trim(body_txt:gsub("%s+", " "))
            if body_txt == "" then return end
            local ts_num = tonumber(ts) or 0
            local st_label = normalize_stage_label((stage or "") .. " " .. body_txt)
            local label = (ts_num > 0) and fmt_hhmm_cst(ts_num, time_label) or common.trim(time_label or "")
            local sig = tostring(ts_num) .. "|" .. label .. "|" .. body_txt:sub(1, 64)
            if not seen[sig] then
                seen[sig] = true
                entries[#entries + 1] = {
                    ts = ts_num,
                    time_label = label,
                    stage = st_label,
                    text = body_txt,
                    seq = #entries + 1,
                }
            end
        end

        local sources_to_scan = {}
        if type(raw_body) == "string" and raw_body ~= "" then sources_to_scan[#sources_to_scan + 1] = raw_body end
        if type(desc_raw) == "string" and desc_raw ~= "" then sources_to_scan[#sources_to_scan + 1] = desc_raw end

        for _, blob in ipairs(sources_to_scan) do
            local structured_before = #entries

            -- 0. 解析 RSS 2.0 / Atom（如 incident.io 的 /incidents/<id>/feed.rss 逐阶段更新）
            if blob:find("<item[%s>]", 1) or blob:find("<entry[%s>]", 1) then
                local feed_items = M.parse_feed_xml(blob, 30)
                for _, fi in ipairs(feed_items) do
                    local body_txt = (fi.desc ~= "" and fi.desc) or fi.title
                    push_entry(fi.ts, fi.pub_raw, (fi.title or "") .. " " .. body_txt, body_txt)
                end
            end

            -- 1. 解析 JSON 嵌入（Atlassian Statuspage incident_updates / Instatus JSON）
            if #entries == structured_before then
                local ok_j, obj = pcall(jn.json.decode, blob)
                if ok_j and type(obj) == "table" then
                    local up_lists = {}
                    if type(obj.incident_updates) == "table" then up_lists[#up_lists + 1] = obj.incident_updates end
                    if type(obj.incident) == "table" and type(obj.incident.incident_updates) == "table" then
                        up_lists[#up_lists + 1] = obj.incident.incident_updates
                    end
                    if type(obj.updates) == "table" then up_lists[#up_lists + 1] = obj.updates end
                    for _, ul in ipairs(up_lists) do
                        for _, u in ipairs(ul) do
                            if type(u) == "table" then
                                local t_raw = u.created_at or u.createdAt or u.display_at or u.updated_at or u.timestamp or ""
                                local msg = u.body or u.message or u.description or u.text or ""
                                local st = u.status or u.state or ""
                                local ep = common.parse_timestamp(t_raw) or 0
                                push_entry(ep, t_raw, st, msg)
                            end
                        end
                    end
                end
            end

            -- 2. 从 HTML / RSS description 提取嵌套的 JSON 对象片段（如 Instatus __NEXT_DATA__）
            -- 先按单层 {...} 分块再字段匹配，避免 [^}]* 在大 HTML 上产生 O(N^2) 回溯
            if #entries == structured_before then
                for obj_str in blob:gmatch("{[^%{%}]+}") do
                    if #obj_str <= 4000 and obj_str:find('"status"', 1, true) then
                        local status_v = obj_str:match('"status"%s*:%s*"([^"]+)"')
                        local msg_v = obj_str:match('"message"%s*:%s*"([^"]-)"') or obj_str:match('"body"%s*:%s*"([^"]-)"')
                        local dt_v = obj_str:match('"createdAt"%s*:%s*"([^"]+)"') or obj_str:match('"created_at"%s*:%s*"([^"]+)"')
                        if status_v and msg_v and dt_v then
                            local unesc = msg_v:gsub("\\n", "\n"):gsub('\\"', '"')
                            push_entry(common.parse_timestamp(dt_v) or 0, dt_v, status_v, unesc)
                        end
                    end
                end
            end

            -- 3. Atlassian Statuspage RSS <p><small>Nov 25, 01:10 UTC</small><br><strong>Identified</strong> - ...</p>
            -- 先按 <p>...</p> 分块再局部提取，防止多段 (.-) 跨标签回溯
            if #entries == structured_before then
                for p_inner in blob:gmatch("<[pP][^>]*>(.-)</[pP]>") do
                    if #p_inner <= 2000 then
                        local t_part = p_inner:match("<[sS][mM][aA][lL][lL][^>]*>(.-)</[sS][mM][aA][lL][lL]>")
                        local st_part, body_part = p_inner:match("<[sS][tT][rR][oO][nN][gG][^>]*>(.-)</[sS][tT][rR][oO][nN][gG]>%s*%-?(.*)")
                        if t_part and st_part then
                            local clean_t = common.clean_html(t_part)
                            local ep = common.parse_timestamp(clean_t) or 0
                            if ep == 0 then
                                -- 解析 "Nov 25, 01:10 UTC"（无年份，按当前年 UTC 解析）
                                local mon_s, day_s, hh_s, mm_s = clean_t:match("(%a%a%a)%s+(%d%d?),%s*(%d%d):(%d%d)%s*UTC")
                                local MONTHS_MAP = { jan=1, feb=2, mar=3, apr=4, may=5, jun=6, jul=7, aug=8, sep=9, oct=10, nov=11, dec=12 }
                                local mo = mon_s and MONTHS_MAP[mon_s:lower()]
                                if mo then
                                    local now_utc = os.date("!*t", ref_ts)
                                    local iso = string.format("%04d-%02d-%02dT%02d:%02d:00Z", now_utc.year, mo, tonumber(day_s), tonumber(hh_s), tonumber(mm_s))
                                    ep = common.parse_timestamp(iso) or 0
                                end
                            end
                            push_entry(ep, clean_t, common.clean_html(st_part), body_part or "")
                        end
                    end
                end
            end

            -- 4. 仅当前面结构化源均未提取到任何节点时，再兜底扫纯文本带完整日期时间戳的行
            -- （避免对无时区的 AM/PM 本地渲染如 incident.io PST 页面错当 CST）
            if #entries == 0 then
                local clean_lines = common.clean_html(blob)
                for line in (clean_lines .. "\n"):gmatch("([^\n]+)\n") do
                    local dt_iso = line:match("(%d%d%d%d%-%d%d%-%d%d[T ]%d%d:%d%d:%d%d[^%s]*)")
                    if dt_iso then
                        local ep = common.parse_timestamp(dt_iso) or 0
                        push_entry(ep, dt_iso, line, line)
                    end
                end
            end
        end

        if #entries == 0 then return nil end

        -- 按时间戳从早到晚排序；无明确 timestamp 时保留原文逆序纠正为从早到晚
        local has_ts = false
        for _, e in ipairs(entries) do
            if e.ts and e.ts > 0 then has_ts = true; break end
        end
        if has_ts then
            table.sort(entries, function(a, b)
                if (a.ts or 0) ~= (b.ts or 0) then
                    return (a.ts or 0) < (b.ts or 0)
                end
                return a.seq > b.seq
            end)
        end

        -- 优先筛选统一溯源时间窗 lookback_sec 内的全部阶段；若全部早于该窗则至少保留该故障最近阶段
        local cutoff = ref_ts - lookback_sec
        local in_window = {}
        for _, e in ipairs(entries) do
            if e.ts == 0 or e.ts >= cutoff then
                in_window[#in_window + 1] = e
            end
        end
        local chosen = (#in_window > 0) and in_window or entries
        local lines = {}
        for _, e in ipairs(chosen) do
            lines[#lines + 1] = string.format("[%s] %s：%s",
                e.time_label ~= "" and e.time_label or "时间未知", e.stage, e.text)
        end
        return table.concat(lines, "\n"), #chosen
    end

    -- ----------------------------------------------------------------
    -- 构建本次轮询任务列表（支持 scope="all" | "status" | "x" 按独立频率裁剪）
    -- ----------------------------------------------------------------
    local reset_kinds = {
        rss = true, atom = true, x_rss = true, whenreset_rss = true,
        whenaireset_rss = true, whenreset_json = true, agy_json = true,
        baidu_notices = true, aliyun_notices = true,
    }
    local status_kinds = {
        statuspage_json = true, status_rss = true, deepseek_entireweb = true, grok_statusgator = true,
        opencode_html = true, upptime_json = true,
    }
    local whenreset_products = { codex = "codex", claude = "claude", gemini = "antigravity", grok = "grok" }

    local function origin(url)
        return url:match("^https?://[^/?#]+")
    end

    local function proxy_for(url, product, kind)
        local host = url:match("^https?://([^/:]+)") or ""
        for _, direct in ipairs(common.cfg_list("direct_hosts")) do
            if host:lower() == direct:lower() then return "" end
        end
        local octet = tonumber(host:match("^172%.(%d+)%.") or "")
        if not host:find(".", 1, true) or host:match("^127%.") or host:match("^10%.")
            or host:match("^192%.168%.") or (octet and octet >= 16 and octet <= 31) then
            return ""
        end
        local domestic = product == "deepseek_status" and kind ~= "deepseek_entireweb"
        return common.cfg_string(domestic and "cn_proxy" or "foreign_proxy", "")
    end

    -- 只从用户填写的列表构造请求。显示名和行号不参与基线键。
    function M.build_source_list(needed, fetch_all, scope)
        local list, errors, seen = {}, {}, {}
        local function need(p)
            return fetch_all or (needed and needed[p])
        end
        local function selected(kind, product)
            if product then return need(product) end
            if kind == "agy_json" then return need("antigravity") == true end
            if kind == "whenreset_json" then
                for _, p in pairs(whenreset_products) do
                    if need(p) then return true end
                end
            else
                for _, p in ipairs(common.RESET_PRODUCTS) do
                    if need(p) then return true end
                end
            end
            return false
        end
        local last_status = {}
        local function add(key, index, kind, token, name, url, summary)
            local status = key == "status_sources"
            local mode, minutes, parser = kind:match("^(%a+):(%d+):(.+)$")
            minutes = tonumber(minutes)
            kind = parser or kind
            local base, filter = kind:match("^([%w_]+):(%a+)$")
            if base ~= "fallback" and filter then kind = base else filter = nil end
            local stream = kind == "rss" or kind == "atom" or kind == "x_rss"
            if (mode and (status or (mode ~= "poll" and mode ~= "push") or minutes < 1 or minutes > 1440))
                or (mode == "push" and not stream)
                or (filter and (not stream or (filter ~= "all" and filter ~= "keyword"))) then
                errors[#errors + 1] = key .. " 第 " .. index .. " 行模式、间隔或过滤规则无效"
                return
            end
            local fallback = status and kind:match("^fallback:(.+)$")
            kind = fallback or kind
            local valid = status and status_kinds or reset_kinds
            local product = common.norm_product(token)
            local wildcard = token == "*" and not status and kind ~= "x_rss" and kind ~= "whenreset_rss"
            local product_ok = wildcard or (product and (product:match("_status$") ~= nil) == status)
            if not valid[kind] or not product_ok or not name or name == "" or not origin(url or "")
                or (summary and kind ~= "aliyun_notices" and (kind ~= "statuspage_json" or origin(summary) ~= origin(url)))
                or (kind == "aliyun_notices" and (product ~= "aliyun" or not origin(summary or "")))
                or (kind == "baidu_notices" and product ~= "baidu")
                or (kind == "opencode_html" and product ~= "opencode_status")
                or (kind == "agy_json" and product and product ~= "antigravity")
                or (kind == "deepseek_entireweb" and product ~= "deepseek_status")
                or (kind == "grok_statusgator" and product ~= "grok_status") then
                errors[#errors + 1] = key .. " 第 " .. index .. " 行配置无效"
                return
            end
            if kind == "whenreset_json" and product and not (product == "codex" or product == "claude"
                or product == "antigravity" or product == "grok") then
                errors[#errors + 1] = key .. " 第 " .. index .. " 行产品不在此接口覆盖范围内"
                return
            end
            if not selected(kind, product) then return end
            local id = kind .. ":" .. (product or "*") .. ":" .. common.fnv1a_hex(url)
            if fallback and not last_status[product] then
                errors[#errors + 1] = key .. " 第 " .. index .. " 行备用源缺少同产品主源"
                return
            end
            if seen[id] then return end
            seen[id] = true
            local src = {
                id = id, kind = kind, product = product, name = name, url = url,
                mode = mode or "poll", minutes = minutes, filter = filter,
                summary_url = summary, proxy = proxy_for(url, product, kind),
            }
            if fallback then
                local previous = last_status[product]
                src.id = previous.id
                previous.fallback = src
            else
                list[#list + 1] = src
            end
            if status then last_status[product] = src end
        end
        local function read_list(key)
            for i, line in ipairs(common.cfg_list(key)) do
                local p = {}
                for field in (line .. "|"):gmatch("(.-)|") do p[#p + 1] = common.trim(field) end
                if #p == 4 or #p == 5 then
                    add(key, i, p[1], p[2], p[3], p[4], p[5])
                else
                    errors[#errors + 1] = key .. " 第 " .. i .. " 行字段数错误"
                end
            end
        end
        if scope ~= "status" then
            read_list("reset_sources")
            local template = common.cfg_string("x_rss_template", "")
            for i, line in ipairs(common.cfg_list("x_accounts")) do
                local prefix, rule, rest = line:match("^(%a+:%d+:)(%a+)|(.+)$")
                local product, handle = (rest or line):match("^([%w_%-]+)%s*|%s*@?([%w_]+)$")
                if handle and template:find("{handle}", 1, true) then
                    local kind = prefix and (prefix .. "x_rss:" .. rule) or "x_rss"
                    add("x_accounts", i, kind, product, "@" .. handle, (template:gsub("{handle}", handle)))
                else
                    errors[#errors + 1] = "x_accounts 第 " .. i .. " 行账号或地址模板无效"
                end
            end
            for i, line in ipairs(common.cfg_list("extra_rss_feeds")) do
                local product, url = line:match("^([%w_%-]+)|(https?://.+)$")
                add("extra_rss_feeds", i, "rss", product or "*", "RSS #" .. i, url or line)
            end
        end
        if scope ~= "x" then read_list("status_sources") end
        return list, errors
    end

    -- ----------------------------------------------------------------
    -- RSS 2.0 / Atom XML 解析（提取前 N 条）
    -- ----------------------------------------------------------------
    -- 两种入口共用过滤规则和去重键，跨来源的同一条 X 公告只处理一次。
    function M.reset_item(src, it)
        local combined = it.title == it.desc and it.title or (it.title .. "\n" .. it.desc)
        local is_x = src.kind == "x_rss"
        local default_all = not src.filter and not is_x and src.product
        if src.filter ~= "all" and not default_all and not M.looks_like_reset_tweet(combined, is_x) then return end
        local xid = it.x_status_id
        local ref = it.link ~= "" and it.link or (it.guid ~= "" and (src.id .. "|" .. it.guid) or (tostring(it.ts) .. "|" .. combined))
        return {
            event_key = xid and ("x:" .. xid) or ("rss:" .. common.fnv1a_hex((src.product or "*") .. "|" .. ref)),
            product = src.product, source_name = src.name,
            source_url = it.x_status_url or it.link, x_status_id = xid,
            title = common.clip(it.title ~= "" and it.title or combined, 120),
            raw_text = combined, announced_ts = it.ts,
        }
    end

    local function extract_tag(seg, tag)
        local v = seg:match("<" .. tag .. "[^>]->%s*<!%[CDATA%[(.-)%]%]>%s*</" .. tag .. ">")
        if v then return common.trim(v) end
        v = seg:match("<" .. tag .. "[^>]->(.-)</" .. tag .. ">")
        if v then return common.unescape(common.trim(v)) end
        return ""
    end

    function M.parse_feed_xml(xml, max_items)
        if type(xml) ~= "string" or xml == "" then return {} end
        max_items = max_items or 15
        local items = {}

        -- 优先尝试 RSS 2.0 <item>
        local is_atom = false
        local pat = "<item[%s>](.-)</item>"
        if not xml:find("<item[%s>]", 1) and xml:find("<entry[%s>]", 1) then
            is_atom = true
            pat = "<entry[%s>](.-)</entry>"
        end

        for seg in xml:gmatch(pat) do
            local title = common.clean_html(extract_tag(seg, "title"))
            local link = extract_tag(seg, "link")
            if link == "" or is_atom then
                local href = seg:match('<link[^>]-rel="alternate"[^>]-href="([^"]+)"')
                    or seg:match('<link[^>]-href="([^"]+)"')
                if href and href ~= "" then link = common.unescape(href) end
            end
            local guid = extract_tag(seg, is_atom and "id" or "guid")
            local pub = extract_tag(seg, is_atom and "published" or "pubDate")
            if pub == "" then pub = extract_tag(seg, "updated") end
            if pub == "" then pub = extract_tag(seg, "dc:date") end

            local desc_raw = extract_tag(seg, "content:encoded")
            if desc_raw == "" then desc_raw = extract_tag(seg, "description") end
            if desc_raw == "" then desc_raw = extract_tag(seg, is_atom and "content" or "summary") end
            if desc_raw == "" and is_atom then desc_raw = extract_tag(seg, "summary") end
            local desc = common.clean_html(desc_raw)

            local x_id, x_url = M.extract_x_status_id(link .. " " .. desc_raw)
            local ts = common.parse_timestamp(pub) or 0

            items[#items + 1] = {
                title = title,
                link = common.trim(link),
                guid = guid ~= "" and guid or link,
                pub_raw = pub,
                ts = ts,
                desc = desc,
                desc_raw = desc_raw,
                x_status_id = x_id,
                x_status_url = x_url,
            }
            if #items >= max_items then break end
        end

        return items
    end

    -- ----------------------------------------------------------------
    -- 从具体源结果构造统一候选事件列表
    -- ----------------------------------------------------------------
    local function map_whenaireset_product(title, desc)
        local tag = tostring(title or ""):match("^%[([^%]]+)%]") or ""
        local tlow = tag:lower()
        local dlow = (tostring(title or "") .. " " .. tostring(desc or "")):lower()
        if tlow:find("codex", 1, true) then return "codex" end
        if tlow:find("antigravity", 1, true) then return "antigravity" end
        if tlow:find("claude", 1, true) then return "claude" end
        if tlow:find("grok", 1, true) then
            if dlow:find("grok bot", 1, true) or dlow:find("@bot", 1, true) then
                return "grok_bot"
            end
            return "grok"
        end
        if tlow:find("glm", 1, true) then return "glm" end
        if tlow:find("qoder", 1, true) then return "qoder" end
        if tlow:find("kimi", 1, true) then return "kimi" end
        if tlow:find("gemini", 1, true) then return "gemini_cli" end
        if tlow:find("cursor", 1, true) then return "cursor" end
        return nil
    end

    local function infer_whenaireset_kind(title)
        local tlow = tostring(title or ""):lower()
        if tlow:find("direct reset", 1, true) then return "direct_reset", true end
        if tlow:find("banked reset", 1, true) or tlow:find("reset card", 1, true) then return "banked_reset", true end
        if tlow:find("scheduled", 1, true) or tlow:find("upcoming", 1, true) then return "scheduled_reset", false end
        if tlow:find("rule change", 1, true) then return "rule_change", false end
        return nil, false
    end

    local function infer_status_stage(text)
        local low = tostring(text or ""):lower()
        if (has_word(low, "resolved") and not low:find("not resolved", 1, true)) or low:find("已恢复", 1, true) then
            return "status_resolved", false
        end
        local is_major = low:find("major outage", 1, true) ~= nil
            or low:find("critical", 1, true) ~= nil
            or low:find("all models", 1, true) ~= nil
            or low:find("全面中断", 1, true) ~= nil
        return "status_incident", is_major
    end

    -- 公告列表只给出北京时间日期。详情请求放在基线、去重与时效判断之后。
    local function cloud_notices(src, body)
        local items, parsed = {}, 0
        local function add(date, url, title)
            local ts = common.parse_timestamp(date .. "T00:00:00+08:00")
            if not ts then return end
            parsed = parsed + 1
            title = common.clean_html(title)
            if not (M.looks_like_reset_tweet(title, false) or title:find("千帆") or title:find("文心")) then return end
            items[#items + 1] = {
                event_key = "notice:" .. src.product .. ":" .. common.fnv1a_hex(url),
                product = src.product, source_name = src.name, source_url = url,
                title = title, raw_text = title, announced_ts = ts, notice_date = date,
                notice_kind = src.kind, notice_proxy = proxy_for(url, src.product, src.kind),
            }
        end
        if src.kind == "baidu_notices" then
            for path, card in body:gmatch('<a[^>]-href="(/news/notice_[%w%-]+)"[^>]*>(.-)</a>') do
                local date, title = card:match("^(.-)<h2[^>]*>(.-)</h2>")
                local d, m, y = common.clean_html(date):match("(%d+)%s*/%s*(%d+)%s*月%s*(%d%d%d%d)")
                if y then add(string.format("%s-%02d-%02d", y, tonumber(m), tonumber(d)), origin(src.url) .. path, title) end
            end
        else
            for id, card in body:gmatch('id="announcement%-(%d+)"[^>]*>(.-)</strong>') do
                local date = card:match("<h3[^>]*>(%d%d%d%d%-%d%d%-%d%d)</h3>")
                local title = card:match("<a[^>]*>(.-)</a>")
                if date and title then add(date, src.summary_url:gsub("/+$", "") .. "/" .. id, title) end
            end
        end
        if parsed == 0 then error("未识别到云平台公告列表") end
        return items
    end

    function M.attach_notice_detail(cand, body)
        local published, content
        if cand.notice_kind == "baidu_notices" then
            published, content = body:match('</h2>%s*<span[^>]*>([%d%-: ]+)</span>(.-)</div></div></div>')
        else
            published = body:match('data%-testid="notice%-create%-time">([%d%-: ]+)<')
            -- 百炼详情页由浏览器渲染，静态页面只提供摘要。
            content = body:match('<meta name="description" content="([^"]+)"')
        end
        if published then
            local ts = common.parse_timestamp(published:gsub(" ", "T") .. "+08:00")
            if ts then cand.announced_ts, cand.notice_date = ts, nil end
        end
        if content then cand.raw_text = cand.title .. "\n" .. common.clean_html(content) end
    end

    local function official_probe(src, body)
        local state, text
        if src.kind == "opencode_html" then
            state = body:match('<body[^>]-data%-status="(%w+)"')
            text = common.clean_html(body:match('<p id="summary"[^>]*>(.-)</p>'))
        else
            local services = jn.json.decode(body)
            if #services ~= 1 then error("需要单服务 Upptime 状态摘要") end
            state, text = services[1].status, services[1].name
        end
        local down = state == "down" or state == "degraded" or state == "outage"
        if not down and state ~= "operational" and state ~= "up" then error("官方状态未知") end
        local tag = down and "outage" or "normal"
        local stage = state == "degraded" and "性能下降" or (down and "服务异常" or "服务正常")
        return {{
            event_key = src.id .. ":" .. tag, probe_key = src.id, probe_state = tag,
            is_state_probe = true, official_probe = true, preverified_structured = true,
            product = src.product, source_name = src.name, source_url = src.url,
            event_kind = down and "status_incident" or "status_resolved",
            is_major = down and state ~= "degraded", stage_label = stage,
            title = src.name .. "：" .. stage, raw_text = state .. " " .. (text or ""),
            announced_ts = os.time(), time_label = "观测",
        }}
    end

    function M.extract_candidates(src, body, needed_products, include_unsubscribed)
        local candidates = {}

        local function wants(prod)
            if src.product and prod ~= src.product then return false end
            if include_unsubscribed then return true end
            if not prod then return true end
            return needed_products and needed_products[prod] == true
        end

        if src.kind == "baidu_notices" or src.kind == "aliyun_notices" then
            return wants(src.product) and cloud_notices(src, body) or {}
        elseif src.kind == "opencode_html" or src.kind == "upptime_json" then
            return wants(src.product) and official_probe(src, body) or {}
        elseif src.kind == "whenreset_json" then
            local data = jn.json.decode(body)
            assert(data and type(data.events) == "table", "缺少 events")
            local kinds = { reset = "direct_reset", card = "banked_reset" }
            local scopes = {
                all = "全部用户", paid = "付费用户", affected = "受影响用户",
                plus_pro_business = "Plus、Pro 和 Business", max = "Max",
            }
            local by_post = {}
            candidates.item_count = #data.events
            for _, ev in ipairs(data.events) do
                local prod = whenreset_products[ev.provider]
                local kind = kinds[ev.type]
                local ts = common.parse_timestamp(ev.landedAt)
                if prod and wants(prod) and kind and ev.id and ts and ts <= os.time()
                    and not ev.silent and not ev.provisional then
                    local posts = ev.sources or {}
                    local post = posts[1] or {}
                    for _, p in ipairs(posts) do
                        if p.role == "landed" then post = p break end
                    end
                    local xid, xurl = M.extract_x_status_id(post.url)
                    xid = xid or post.postId
                    local title = common.PRODUCT_LABELS[prod] .. (ev.type == "card" and " 发放重置卡" or " 额度已重置")
                    local reason = type(ev.reasonNote) == "table" and ev.reasonNote["zh-CN"] or nil
                    local scope = scopes[ev.scope] or ""
                    local key = "wr-event:" .. tostring(ev.id)
                    local cand = {
                        event_key = key, provider_key = key,
                        product = prod, event_kind = kind, is_major = ev.scope == "all" or ev.scope == "paid",
                        source_name = src.name, source_author = post.account,
                        source_url = xurl or post.url or origin(src.url), x_status_id = xid,
                        title = title, raw_text = title .. (reason and ("，原因：" .. reason) or ""),
                        scope = scope, announced_ts = ts, time_label = "生效",
                        preverified_structured = true, is_curated_reset = true, localized = true,
                    }
                    -- 同一帖可能被多轮重置引用。仅让最接近发帖时间的一轮与原帖共用去重键。
                    if xid and post.role ~= "pre" then
                        local prev = by_post[xid]
                        local at = common.parse_timestamp(post.at) or ts
                        if not prev or math.abs(ts - at) < math.abs(prev.announced_ts - at) then
                            if prev then prev.event_key = prev.provider_key end
                            cand.event_key = "x:" .. xid
                            by_post[xid] = cand
                        end
                    end
                    candidates[#candidates + 1] = cand
                end
            end
            return candidates
        end

        if src.kind == "agy_json" then
            local data = jn.json.decode(body)
            assert(data and type(data.data) == "table", "缺少 data")
            local function push(node, scheduled)
                if type(node) ~= "table" then return end
                local post = node.source or (node.sources or {})[1] or {}
                local xid, xurl = M.extract_x_status_id(post.url)
                local id = tostring(node.id or "")
                local ts = common.parse_timestamp(node.announced_at or post.posted_at or node.scheduled_for or "") or 0
                local text = common.trim(node.text)
                if text == "" and not scheduled then return end
                local kind = scheduled and "scheduled_reset" or "direct_reset"
                local scheduled_ts = scheduled and common.parse_timestamp(node.scheduled_for)
                if scheduled_ts then text = text .. "\n预计生效：" .. common.format_cst(scheduled_ts) end
                local echoes = {}
                for _, ref in ipairs(node.sources or {}) do
                    local ref_id = M.extract_x_status_id(ref.url)
                    if ref.role == "echo" and ref_id and ref_id ~= xid then
                        echoes[#echoes + 1] = "x:" .. ref_id
                    end
                end
                local author = post.author or (xurl or ""):match("com/([%w_]+)/status/")
                local homepage = ((data.meta or {}).attribution or ""):match("https?://[%w%.%-]+")
                candidates[#candidates + 1] = {
                    event_key = (xid and not scheduled) and ("x:" .. xid) or ("agy:" .. kind .. ":" .. (id ~= "" and id or ts)),
                    product = "antigravity", event_kind = kind, is_major = not scheduled and node.kind == "everyone",
                    source_name = src.name, source_home = homepage or origin(src.url),
                    source_author = author, source_url = xurl or post.url or origin(src.url), echoes = echoes,
                    x_status_id = xid,
                    title = scheduled and "Antigravity 额度重置预告" or "Antigravity 额度重置",
                    raw_text = text, announced_ts = ts,
                    preverified_structured = true, is_curated_reset = true,
                }
            end
            push(data.data.latest_reset, false)
            push(data.data.scheduled_reset, true)
            return candidates
        end

        if src.kind == "deepseek_entireweb" then
            local clean = common.clean_html(body)
            local pos = clean:find("首页 › DeepSeek", 1, true)
                or clean:find("DeepSeek 当前", 1, true)
                or clean:find("DeepSeek", 1, true)
                or 1
            -- 只取顶部状态卡片区域，避免页面底部 FAQ 科普里的“故障/中断”字眼误触发
            local hero = clean:sub(pos, pos + 1500)
            local h1 = tonumber(
                hero:match("其中%s*(%d+)%s*次是在过去一小时")
                or hero:match("(%d+)%s*已报告的问题%s*最近 1 小时")
                or hero:match("最近 1 小时%s*(%d+)")
                or hero:match("(%d+)%s*reported problems%s*last hour")
                or clean:match("状态 Operational.-最近 1 小时%s*(%d+)")
                or ""
            )
            local h24 = tonumber(
                hero:match("共收到%s*(%d+)%s*次用户报告")
                or hero:match("(%d+)%s*已报告的问题%s*最近 24 小时")
                or hero:match("最近 24 小时%s*(%d+)")
                or ""
            )
            local is_normal = (hero:find("当前运行正常", 1, true) ~= nil)
                or (hero:find("运行一切顺利", 1, true) ~= nil)
                or (hero:find("未检测到任何进行中的故障", 1, true) ~= nil)
                or (clean:find("状态 Operational", 1, true) ~= nil)
            local explicit_down = (not is_normal) and (
                hero:find("可能存在问题", 1, true) ~= nil
                or hero:find("检测到故障", 1, true) ~= nil
                or hero:find("目前正经历", 1, true) ~= nil
                or hero:find("Possible problems", 1, true) ~= nil
                or hero:find("Major Outage", 1, true) ~= nil
            )
            local thresh = common.cfg_num("deepseek_entireweb_threshold", 50)
            local probe_down = explicit_down or (h1 ~= nil and h1 >= thresh)
            local probe_up = is_normal and (not probe_down)
            -- 未知页面结构/拦截页不触发状态切换，避免解析退化误报故障
            if not probe_down and not probe_up then
                return candidates
            end
            local state_tag = probe_down and "outage" or "normal"
            candidates[#candidates + 1] = {
                event_key = "ds_entireweb_probe:" .. state_tag,
                probe_key = "ds_entireweb",
                probe_state = state_tag,
                is_state_probe = true,
                preverified_structured = true,
                product = "deepseek_status",
                event_kind = probe_down and "status_incident" or "status_resolved",
                is_major = probe_down and (explicit_down or h1 >= thresh * 2),
                stage_label = probe_down and "监测异常" or "已恢复",
                source_name = src.name,
                source_url = src.url,
                title = probe_down and "DeepSeek 服务状态异常（Entireweb 监测）" or "DeepSeek 服务已恢复正常（Entireweb 监测）",
                raw_text = (probe_down and "监测到异常" or "运行正常")
                    .. (h1 and ("；最近1小时用户报告=" .. h1) or "")
                    .. (h24 and ("；最近24小时用户报告=" .. h24) or ""),
                time_label = "观测",
                announced_ts = os.time(),
                skip_unless_state_changed = true,
            }
            return candidates
        end

        if src.kind == "grok_statusgator" then
            if not wants("grok_status") then return candidates end
            local p1 = body:find("Last checked from Grok official status page", 1, true)
                or body:find("Is Grok down?", 1, true)
            if not p1 then return candidates end
            local p2 = body:find("Grok outage reports", p1, true)
                or body:find("Recent community", p1, true)
                or (p1 + 3500)
            local hero = common.clean_html(body:sub(p1, math.min(#body, p2)))
            local check_low = hero:lower()
                :gsub("report an outage", "")
                :gsub("user%-submitted reports? of outages?", "")
            local is_normal = (check_low:find("grok is up", 1, true) ~= nil)
                or (check_low:find("service was operational", 1, true) ~= nil)
            local explicit_down = (not is_normal) and (
                check_low:find("grok is down", 1, true) ~= nil
                or check_low:find("service was down", 1, true) ~= nil
                or check_low:find("service is down", 1, true) ~= nil
                or check_low:find("service was degraded", 1, true) ~= nil
                or check_low:find("service was having issues", 1, true) ~= nil
                or check_low:find("experiencing an outage", 1, true) ~= nil
                or check_low:find("facing minor", 1, true) ~= nil
                or check_low:find("facing major", 1, true) ~= nil
                or check_low:find("major outage", 1, true) ~= nil
                or check_low:find("partial outage", 1, true) ~= nil
                or check_low:find("not operational", 1, true) ~= nil
            )
            -- 严格三态隔离：未命中明确 Up 也未命中明确 Down 时按 unknown 静默跳过
            if not explicit_down and not is_normal then
                return candidates
            end
            local unhealthy = explicit_down
            local state_tag = unhealthy and "outage" or "normal"
            candidates[#candidates + 1] = {
                event_key = "grok_sg_probe:" .. state_tag,
                probe_key = "grok_sg",
                probe_state = state_tag,
                is_state_probe = true,
                preverified_structured = true,
                product = "grok_status",
                event_kind = unhealthy and "status_incident" or "status_resolved",
                is_major = unhealthy and (check_low:find("major outage", 1, true) ~= nil or check_low:find("grok is down", 1, true) ~= nil),
                stage_label = unhealthy and "状态异常" or "已恢复",
                components_summary = unhealthy and "Grok ⚠️状态异常" or "Grok ✅运行正常",
                source_name = src.name,
                source_url = src.url,
                title = unhealthy and "Grok 服务状态异常（StatusGator 监测）" or "Grok 服务已恢复正常（StatusGator 监测）",
                raw_text = "Grok 第三方监测：" .. common.clip(hero:gsub("\n+", " "), 360),
                time_label = "观测",
                announced_ts = os.time(),
                skip_unless_state_changed = true,
            }
            return candidates
        end

        if src.kind == "statuspage_json" then
            if not wants(src.product) then return candidates end
            local ok_j, data = pcall(jn.json.decode, body)
            if not (ok_j and type(data) == "table" and type(data.incidents) == "table") then
                error("缺少 incidents")
            end
            candidates.item_count = #data.incidents
            for idx = 1, math.min(15, #data.incidents) do
                local inc = data.incidents[idx]
                if type(inc) == "table" then
                    local inc_id = tostring(inc.id or "")
                    local clean_link = common.trim(inc.shortlink or "")
                    if clean_link == "" and inc_id ~= "" then
                        clean_link = origin(src.url) .. "/incidents/" .. inc_id
                    end
                    local scheme, rest = clean_link:match("^(https?://)(.+)$")
                    if scheme and rest then clean_link = scheme .. rest:gsub("//+", "/") end

                    local inc_status = tostring(inc.status or ""):lower()
                    local impact = tostring(inc.impact or "none"):lower()
                    local st_kind = (inc_status == "resolved" or inc_status == "postmortem") and "status_resolved" or "status_incident"
                    local is_maj = (st_kind == "status_incident") and (impact == "major" or impact == "critical")
                    local st_label = stage_cn_short(inc_status, st_kind == "status_resolved")
                    local imp_lbl = impact_badge(impact)

                    -- 当前受影响组件快照与确定性签名
                    local comp_sig_parts, affected = {}, {}
                    local inc_comps = type(inc.components) == "table" and inc.components or {}
                    for _, c in ipairs(inc_comps) do
                        if type(c) == "table" and c.name then
                            if c.id then affected[c.id] = true end
                            comp_sig_parts[#comp_sig_parts + 1] = tostring(c.name) .. ":" .. tostring(c.status or "")
                        end
                    end
                    table.sort(comp_sig_parts)
                    local comp_sig = table.concat(comp_sig_parts, ";")
                    local comp_summary = M.format_status_components(inc_comps, 6)

                    -- 按时间正序整理完整更新节点与每次组件变更轨迹
                    local raw_upds = (type(inc.incident_updates) == "table" and #inc.incident_updates > 0)
                        and inc.incident_updates
                        or { { id = inc_id, status = inc_status, created_at = inc.updated_at or inc.created_at, body = inc.name } }
                    local asc = {}
                    for ui, u in ipairs(raw_upds) do
                        if type(u) == "table" then
                            local t_raw = u.created_at or u.display_at or u.updated_at or inc.updated_at or inc.created_at or ""
                            local uts = common.parse_timestamp(t_raw) or 0
                            asc[#asc + 1] = { u = u, ts = uts, seq = ui }
                        end
                    end
                    table.sort(asc, function(a, b)
                        if a.ts ~= b.ts then return a.ts < b.ts end
                        return a.seq > b.seq
                    end)

                    local tl_lines = {}
                    local start_i = math.max(1, #asc - 11)
                    for ai = start_i, #asc do
                        local u = asc[ai].u
                        local uts = asc[ai].ts
                        local tstr = uts > 0 and fmt_hhmm_cst(uts, "") or "时间未知"
                        local ustage = normalize_stage_label(u.status or "")
                        local deltas = {}
                        if type(u.affected_components) == "table" then
                            for _, ac in ipairs(u.affected_components) do
                                if type(ac) == "table" and ac.name then
                                    if ac.code then affected[ac.code] = true end
                                    local cn = short_comp_name(ac.name)
                                    local os_raw = tostring(ac.old_status or "")
                                    local ns_raw = tostring(ac.new_status or "")
                                    if os_raw ~= "" and ns_raw ~= "" and os_raw ~= ns_raw then
                                        deltas[#deltas + 1] = cn .. " " .. comp_status_badge(os_raw) .. "→" .. comp_status_badge(ns_raw)
                                    elseif ns_raw ~= "" then
                                        deltas[#deltas + 1] = cn .. " " .. comp_status_badge(ns_raw)
                                    end
                                end
                            end
                        end
                        local delta_str = (#deltas > 0) and (" [组件变动: " .. table.concat(deltas, "；") .. "]") or ""
                        local btxt = common.trim(common.clean_html(u.body or ""))
                        tl_lines[#tl_lines + 1] = string.format("[%s] %s%s：%s",
                            tstr, ustage, delta_str, btxt ~= "" and btxt or tostring(inc.name or ""))
                    end

                    local latest = asc[#asc]
                    local latest_u = latest and latest.u or {}
                    local latest_id = tostring(latest_u.id or latest_u.updated_at or latest_u.created_at or inc.updated_at or "")
                    local latest_ts = (latest and latest.ts > 0) and latest.ts
                        or (common.parse_timestamp(inc.updated_at or inc.created_at or "") or 0)
                    local state_sig = common.fnv1a_hex(inc_id .. "|" .. latest_id .. "|" .. inc_status .. "|" .. impact .. "|" .. comp_sig)
                    local inc_sig = common.fnv1a_hex(src.product .. "|" .. (inc_id ~= "" and inc_id or clean_link))
                    local inc_phase = (st_kind == "status_resolved") and "resolved" or "incident"

                    local has_summary_lookup = src.summary_url ~= nil and next(affected) ~= nil
                    -- 同一事故关闭后可能重新打开，第二次恢复要单独通知。
                    local closed = false
                    for _, entry in ipairs(asc) do
                        local stage = entry.u.status
                        if stage == "resolved" or stage == "postmortem" then
                            closed = true
                        elseif closed and (stage == "investigating" or stage == "identified" or stage == "monitoring") then
                            inc_sig = inc_sig .. ":" .. tostring(entry.ts)
                            closed = false
                        end
                    end
                    candidates[#candidates + 1] = {
                        event_key = "st:" .. src.product .. ":" .. state_sig,
                        incident_notify_key = "stinc:" .. src.product .. ":" .. inc_phase .. ":" .. inc_sig,
                        resolved_once_key = (st_kind == "status_resolved") and ("stres:" .. src.product .. ":" .. inc_sig) or nil,
                        product = src.product,
                        event_kind = st_kind,
                        is_major = is_maj,
                        impact = imp_lbl,
                        stage_label = st_label,
                        components_summary = comp_summary,
                        source_name = src.name,
                        source_url = clean_link ~= "" and clean_link or src.url,
                        title = tostring(inc.name or ""),
                        raw_text = tostring(inc.name or "") .. "\n" .. common.trim(common.clean_html(latest_u.body or "")),
                        timeline_text = table.concat(tl_lines, "\n"),
                        affected = affected, needs_status_lookup = has_summary_lookup,
                        status_detail_url = has_summary_lookup and src.summary_url or nil,
                        status_is_summary_json = has_summary_lookup,
                        status_proxy = src.proxy or "",
                        announced_ts = latest_ts,
                        preverified_structured = true,
                    }
                end
            end
            return candidates
        end

        assert(body:find("<rss[%s>]") or body:find("<feed[%s>]") or body:find("<item[%s>]"), "非 RSS/Atom 内容")
        local items = M.parse_feed_xml(body, 50)
        candidates.item_count = #items
        for _, it in ipairs(items) do
            candidates.latest_ts = math.max(candidates.latest_ts or 0, it.ts or 0)
            if src.kind == "whenreset_rss" then
                local xid = it.x_status_id
                local ev_key = xid and ("x:" .. xid) or ("wr:" .. src.product .. ":" .. common.fnv1a_hex(it.guid .. it.title))
                local prod = src.product
                local combined = it.title .. "\n" .. it.desc
                if prod == "grok" and combined:lower():find("grok bot", 1, true) then
                    prod = "grok_bot"
                end
                if wants(prod) then
                    candidates[#candidates + 1] = {
                        event_key = ev_key,
                        product = prod,
                        source_name = src.name,
                        source_url = it.x_status_url or it.link,
                        x_status_id = xid,
                        title = it.title,
                        raw_text = combined,
                        announced_ts = it.ts,
                        is_curated_reset = true,
                    }
                end
            elseif src.kind == "whenaireset_rss" then
                local prod = map_whenaireset_product(it.title, it.desc)
                local kind_hint, major_hint = infer_whenaireset_kind(it.title)
                if prod and kind_hint and wants(prod) then
                    local slug_key = "war:" .. prod .. ":" .. kind_hint .. ":" .. tostring(math.floor((it.ts or 0) / 60)) .. ":" .. common.fnv1a_hex(it.link .. "|" .. it.title)
                    candidates[#candidates + 1] = {
                        event_key = it.x_status_id and ("x:" .. it.x_status_id) or slug_key,
                        product = prod,
                        event_kind = kind_hint,
                        is_major = major_hint,
                        source_name = src.name,
                        source_url = it.x_status_id and it.x_status_url or it.link,
                        x_status_id = it.x_status_id,
                        title = it.title,
                        raw_text = it.title .. "\n" .. it.desc,
                        announced_ts = it.ts,
                        preverified_structured = true,
                        is_curated_reset = true,
                    }
                end
            elseif src.kind == "status_rss" then
                if wants(src.product) then
                    local clean_link = common.trim(it.link)
                    local scheme, rest = clean_link:match("^(https?://)(.+)$")
                    if scheme and rest then
                        clean_link = scheme .. rest:gsub("//+", "/")
                    end
                    local combined = it.title .. "\n" .. it.desc
                    local latest_text = it.desc:match("^([^\n]+)") or it.title
                    if normalize_stage_label(latest_text) == "Update" then latest_text = it.title end
                    local st_kind, is_maj = infer_status_stage(latest_text)
                    local desc_norm = common.trim(tostring(it.desc or ""):gsub("%s+", " "))
                    -- 同一故障每次阶段推进（Investigating→Identified→Monitoring→Resolved）都有新 pubDate / 新 description
                    local stage_sig = common.fnv1a_hex((it.guid or it.link) .. "|" .. it.pub_raw .. "|" .. common.clip(desc_norm, 160))
                    -- 按稳态事故原链 / guid 生成事故级去重键
                    local inc_ref = (clean_link ~= "" and clean_link:find("/incidents/", 1, true) and clean_link)
                        or (it.guid and it.guid ~= "" and it.guid)
                        or (clean_link ~= "" and clean_link)
                        or it.title
                        or stage_sig
                    inc_ref = tostring(inc_ref):gsub("[?#].*$", ""):gsub("/+$", ""):lower()
                    local inc_sig = common.fnv1a_hex(src.product .. "|" .. inc_ref)
                    local inc_phase = (st_kind == "status_resolved") and "resolved" or "incident"
                    local lookback_sec = math.max(5, common.cfg_num("lookback_minutes", 60)) * 60
                    local rss_timeline = M.extract_status_timeline(nil, it.desc_raw, it.ts > 0 and it.ts or os.time(), lookback_sec)
                    local detail_url = (origin(clean_link) == origin(src.url)
                        and clean_link:find("/incidents/", 1, true)) and clean_link or nil
                    candidates[#candidates + 1] = {
                        event_key = "st:" .. src.product .. ":" .. stage_sig,
                        incident_notify_key = "stinc:" .. src.product .. ":" .. inc_phase .. ":" .. inc_sig,
                        resolved_once_key = (st_kind == "status_resolved") and ("stres:" .. src.product .. ":" .. inc_sig) or nil,
                        stage_label = stage_cn_short(latest_text, st_kind == "status_resolved"),
                        product = src.product,
                        event_kind = st_kind,
                        is_major = is_maj,
                        source_name = src.name,
                        source_url = clean_link ~= "" and clean_link or src.url,
                        title = it.title,
                        raw_text = combined,
                        desc_raw = it.desc_raw,
                        timeline_text = rss_timeline or "",
                        needs_status_lookup = (detail_url ~= nil),
                        status_detail_url = detail_url,
                        status_proxy = src.proxy or "",
                        announced_ts = it.ts,
                        preverified_structured = true,
                    }
                end
            else
                local candidate = M.reset_item(src, it)
                if candidate then candidates[#candidates + 1] = candidate end
            end
        end

        return candidates
    end

    return M
end
