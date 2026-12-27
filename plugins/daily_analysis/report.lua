-- report.lua — daily_analysis 新闻合并、板块组装、合并转发发送与持久化

return function(jn, common, sources, enrich, juya, get_bot_uin)
    local M = {}

    local SECTION_DEF = {
        overview = "📊 群聊概况",
        top = "🔥 发言主力军",
        topics = "🔥 今日核心话题",
        scenes = "🎬 群聊名场面",
        quotes = "📖 群圣经 / 高光发言",
        titles = "👑 群友特色头衔 / 画像",
        critique = "🎭 聊天质量分析与人设点评",
        projects = "🧪 开源项目列表",
        ai_monitor = "🤖 今日 AI 重置与官方状态监控",
        news = "📰 今日新闻",
        stats = "📈 本次分析统计",
    }

    function M.parse_sections_config()
        local list = jn.config.get("sections")
        if type(list) ~= "table" or #list == 0 then
            list = {
                "overview||1", "top||1", "topics||8", "quotes||6", "titles||5",
                "critique||4", "projects||15", "ai_monitor||15", "news||50", "stats||1",
            }
        end
        local out = {}
        for _, line in ipairs(list) do
            local key, title, cap = tostring(line):match("^%s*([%w_]+)%s*|%s*([^|]*)%s*|%s*(-?%d+)")
            if key then
                local t = (title ~= "" and title) or SECTION_DEF[key] or key
                out[#out + 1] = { key = key, title = t, cap = tonumber(cap) or 0 }
            end
        end
        -- 旧配置已有金句但没有名场面，沿用其位置。显式 scenes||0 可关闭。
        local at
        for i, sec in ipairs(out) do
            if sec.key == "scenes" then return out end
            if sec.key == "quotes" and sec.cap ~= 0 then at = i end
        end
        if at then table.insert(out, at, {key = "scenes", title = SECTION_DEF.scenes, cap = 5}) end
        return out
    end

    local CN_NUM = { "一", "二", "三", "四", "五", "六", "七", "八", "九", "十" }
    local function num_cn(n)
        n = tonumber(n) or 0
        if n <= 10 then return CN_NUM[n] or tostring(n) end
        if n < 20 then return "十" .. (CN_NUM[n - 10] or "") end
        if n < 100 then
            local t, u = math.floor(n / 10), n % 10
            return (CN_NUM[t] or "") .. "十" .. (u == 0 and "" or (CN_NUM[u] or ""))
        end
        return tostring(n)
    end

    local function chunk_text(text, max)
        max = max or 1500
        local out, buf, size = {}, {}, 0
        local src = tostring(text) .. "\n"
        for line in src:gmatch("([^\n]*)\n") do
            if size + #line + 1 > max and #buf > 0 then
                out[#out + 1] = table.concat(buf, "\n")
                buf, size = {}, 0
            end
            buf[#buf + 1] = line
            size = size + #line + 1
        end
        if #buf > 0 then out[#out + 1] = table.concat(buf, "\n") end
        return out
    end

    local function llm_json_async(system, user, on_done)
        if not (jn.llm and (jn.llm.chat_async or jn.llm.chat)) then
            on_done(nil, "无 LLM")
            return
        end
        local timeout = math.max(30, common.da_num("llm_timeout", 360))
        common.llm_chat_async({
            { role = "system", content = system },
            { role = "user", content = user },
        }, { timeout = timeout }, function(resp, err)
            if err or not resp or resp == "" then
                on_done(nil, tostring(err or "空响应"))
                return
            end
            local obj, perr = common.decode_llm_json(resp, "新闻合并")
            if not obj then
                on_done(nil, perr or "JSON 解析失败")
                return
            end
            on_done(obj, nil)
        end)
    end

    local function prepare_news_merge(articles, juya_items, max_items)
        local wechat, wx_by_id, dropped = {}, {}, 0
        for i, a in ipairs(articles) do
            if #wechat >= 40 then break end
            local t = common.strip_wm(a.title or "")
            local s = common.strip_wm(a.summary or "")
            if t ~= "" or s ~= "" then
                local wid = #wechat + 1
                local w = {
                    wx_id = wid, title = t, summary = s,
                    url = a.url, count = a.count,
                }
                wechat[wid] = w
                wx_by_id[wid] = w
            else
                dropped = dropped + 1
            end
        end
        if dropped > 0 then
            jn.log.info(string.format("[%s] 新闻过滤：%d 条无标题链接未进正文", common.PLUGIN_NAME, dropped))
        end

        local juya_list, juya_by_id, juya_payload = {}, {}, {}
        for _, it in ipairs(juya_items) do
            if #juya_list >= math.min(max_items * 2, 80) then break end
            local jid = #juya_list + 1
            local links = {}
            for _, l in ipairs(it.links or {}) do
                if l.url and l.url ~= "" then links[#links + 1] = l.url end
            end
            local body_detail = (it.detail and it.detail ~= "") and it.detail or (it.summary or "")
            local entry = {
                juya_id = jid,
                title = it.title or "",
                summary = it.summary or "",
                detail = body_detail,
                category = it.category or "",
                links = links,
            }
            juya_list[jid] = entry
            juya_by_id[jid] = entry
            juya_payload[jid] = {
                juya_id = jid,
                title = entry.title,
                summary = entry.summary,
                category = entry.category,
            }
        end

        if #wechat == 0 and #juya_list == 0 then return nil, {}, {} end

        local function fallback_list()
            local out = {}
            for _, j in ipairs(juya_list) do
                out[#out + 1] = { title = j.title, summary = j.detail, links = j.links }
            end
            for _, w in ipairs(wechat) do
                out[#out + 1] = {
                    title = w.title ~= "" and w.title or "公众号文章",
                    summary = w.summary, links = { w.url },
                }
            end
            return out
        end

        -- 无任何公众号文章或关闭事件合并时，直接原样搬运橘鸦完整内容，零 LLM 消耗
        if #wechat == 0 or not common.da_bool("news_event_merge", true) then
            return nil, fallback_list(), fallback_list
        end

        local payload = jn.json.encode({ wechat = wechat, juya = juya_payload })
        local system = string.format([[
你在整理今日 AI 新闻。输入含两类条目：
- wechat：群里抓取总结或合并转发提取的微信公众号文章（wx_id、title、summary、url、count）
- juya：橘鸦 AI 早报的当日条目（juya_id、title、summary、category）

请对比两者并返回严格 JSON：
{"events":[ ... ]}

规则（非常重要，必须严格遵守）：
1. 【橘鸦独占新闻只返回标记】：如果某条 juya 新闻没有任何重合的 wechat 文章，严禁重写其 title/summary/links，只返回标记对象：{"juya_id": 1}，代码会自动原样搬运橘鸦全文与链接！
2. 【重合事件合并到橘鸦】：如果某些 wechat 文章与某条 juya 描述同一事件，把公众号补充的信息合并进该橘鸦新闻中，返回：{"juya_id": 1, "wx_ids": [2], "title": "精炼标题", "summary": "融合橘鸦与公众号要点后的简体中文摘要(≤180字)"}；
3. 【公众号独占新闻】：不与任何 juya 重合的公众号文章，返回：{"wx_ids": [3], "title": "标题", "summary": "摘要"}（若同一事件有多篇公众号合并则在 wx_ids 列出全部编号）；
4. 最多 %d 条，按重要性排序；不要输出除 JSON 以外的任何内容。]], max_items)
        return { system = system, payload = payload, wx_by_id = wx_by_id, juya_by_id = juya_by_id }, nil, fallback_list
    end

    local function parse_merged_news_obj(obj, err, fallback_list, req)
        if not obj or type(obj.events) ~= "table" then
            jn.log.warn("[" .. common.PLUGIN_NAME .. "] 新闻合并失败，降级为顺序罗列: " .. tostring(err))
            return fallback_list()
        end
        local wx_by_id = (req and req.wx_by_id) or {}
        local juya_by_id = (req and req.juya_by_id) or {}
        local out = {}

        local function collect_unique_links(dest, seen, list)
            for _, u in ipairs(list or {}) do
                local s = tostring(u or "")
                if s:find("^https?://") and not seen[s] then
                    seen[s] = true
                    dest[#dest + 1] = s
                end
            end
        end

        for _, e in ipairs(obj.events) do
            if type(e) == "table" then
                local jid = tonumber(e.juya_id)
                local j = jid and juya_by_id[jid] or nil
                local wids = {}
                if type(e.wx_ids) == "table" then
                    for _, wid in ipairs(e.wx_ids) do
                        local wn = tonumber(wid)
                        if wn and wx_by_id[wn] then wids[#wids + 1] = wn end
                    end
                elseif tonumber(e.wx_id) and wx_by_id[tonumber(e.wx_id)] then
                    wids[#wids + 1] = tonumber(e.wx_id)
                end

                local links, lseen = {}, {}
                if j then
                    collect_unique_links(links, lseen, j.links)
                end
                for _, wn in ipairs(wids) do
                    collect_unique_links(links, lseen, { wx_by_id[wn].url })
                end
                if type(e.links) == "table" then
                    collect_unique_links(links, lseen, e.links)
                end

                if j and #wids == 0 and (not e.title or e.title == "") and (not e.summary or e.summary == "") then
                    -- 纯标记原样搬运橘鸦（优先完整 detail，无正文回退 summary）
                    out[#out + 1] = {
                        title = j.title,
                        summary = j.detail,
                        links = links,
                    }
                elseif j then
                    local ttl = common.strip_wm(tostring(e.title or ""))
                    local sum = common.strip_wm(tostring(e.summary or ""))
                    if ttl == "" then ttl = j.title end
                    if sum == "" then sum = j.detail end
                    out[#out + 1] = { title = ttl, summary = sum, links = links }
                elseif #wids > 0 or (e.title and tostring(e.title) ~= "") then
                    local first_w = wids[1] and wx_by_id[wids[1]] or nil
                    local ttl = common.strip_wm(tostring(e.title or ""))
                    local sum = common.strip_wm(tostring(e.summary or ""))
                    if ttl == "" and first_w then ttl = first_w.title ~= "" and first_w.title or "公众号文章" end
                    if sum == "" and first_w then sum = first_w.summary end
                    if ttl ~= "" then
                        out[#out + 1] = { title = ttl, summary = sum, links = links }
                    end
                end
            end
        end
        return out
    end

    local function merge_news_async(articles, juya_items, max_items, on_done)
        local req, immediate, fallback_list = prepare_news_merge(articles, juya_items, max_items)
        if not req then
            on_done(immediate or {})
            return
        end
        llm_json_async(req.system, req.payload, function(obj, err)
            on_done(parse_merged_news_obj(obj, err, fallback_list, req))
        end)
    end

    local function fetch_juya_items(target_ts)
        local feeds = {}
        local list = jn.config.get("news_feeds")
        if type(list) == "table" then
            for _, v in ipairs(list) do
                local u = tostring(v or "")
                if u ~= "" then
                    if u:find("{date}", 1, true) or u:find("/issues/", 1, true) then
                        feeds.issue = feeds.issue or u
                    else
                        feeds.rss = feeds.rss or u
                    end
                end
            end
        end
        if not feeds.rss and not feeds.issue then
            feeds.rss = "https://daily.juya.uk/rss.xml"
            feeds.issue = "https://daily.juya.uk/issues/{date}/"
        end
        if not juya then
            jn.log.warn("[" .. common.PLUGIN_NAME .. "] 橘鸦早报抓取失败: juya 模块未加载")
            return {}
        end
        local ok, url, html, _, ferr = pcall(function()
            return juya.fetch_issue(feeds, os.date("%Y-%m-%d", target_ts or os.time()))
        end)
        if ok and html then
            local items = juya.flatten(juya.parse_issue(html))
            jn.log.info(string.format("[%s] 橘鸦早报抓取成功: %s（%d 条）", common.PLUGIN_NAME, tostring(url), #items))
            return items
        end
        jn.log.warn("[" .. common.PLUGIN_NAME .. "] 橘鸦早报抓取失败: " .. tostring(ok and ferr or url))
        return {}
    end

    local AI_PRODUCT_LABELS = {
        codex = "Codex",
        antigravity = "Antigravity",
        claude = "Claude / Claude Code",
        grok = "Grok",
        grok_bot = "Grok Bot",
        glm = "GLM Coding Plan",
        qoder = "Qoder",
        kimi = "Kimi / Kimi Code",
        gemini_cli = "Gemini CLI",
        cursor = "Cursor",
        openai_status = "OpenAI 服务状态",
        claude_status = "Claude 服务状态",
        deepseek_status = "DeepSeek 服务状态",
        grok_status = "Grok 服务状态",
    }

    local AI_KIND_LABELS = {
        direct_reset = "🎉 直接重置",
        banked_reset = "🎟️ 发放重置卡",
        scheduled_reset = "⏳ 官方预告重置",
        rule_change = "📢 额度/规则变更",
        status_incident = "🚨 官方服务异常",
        status_resolved = "✅ 官方服务恢复",
    }

    local function fetch_ai_monitor_digest()
        if not (jn.database and jn.database.query) then
            return { "暂未获取到 AI 监控数据库权限" }
        end
        local cutoff = os.time() - 86400
        local sql = [[
            SELECT product, event_kind, title, source_url, announced_ts, payload_json
            FROM pluggin_ai_reset_monitor_seen
            WHERE announced_ts >= ?
              AND product NOT IN ('_meta', '')
              AND event_kind IN ('direct_reset', 'banked_reset', 'scheduled_reset', 'rule_change', 'status_incident', 'status_resolved')
            ORDER BY announced_ts DESC, created_at DESC
            LIMIT 40
        ]]
        local ok, rows, err = pcall(jn.database.query, sql, { cutoff })
        if not ok or err or type(rows) ~= "table" or #rows == 0 then
            return { "过去 24 小时各监测平台暂无额度重置或官方服务故障记录" }
        end

        local items = {}
        for _, r in ipairs(rows) do
            local plabel = AI_PRODUCT_LABELS[r.product] or tostring(r.product or "AI服务")
            local klabel = AI_KIND_LABELS[r.event_kind] or tostring(r.event_kind or "动态")
            local ts = tonumber(r.announced_ts) or 0
            local tstr = ts > 0 and os.date("!%m-%d %H:%M", ts + 8 * 3600) or "近期"
            local obj_sum = ""
            if type(r.payload_json) == "string" and r.payload_json ~= "" then
                local okj, pj = pcall(jn.json.decode, r.payload_json)
                if okj and type(pj) == "table" and pj.objective_summary and pj.objective_summary ~= "" then
                    obj_sum = common.strip_wm(tostring(pj.objective_summary))
                end
            end
            local ttl = common.strip_wm(tostring(r.title or ""))
            -- 兜底将旧缓存里残余的显式 UTC/GMT 时间写法统一转为 UTC+8
            local function fix_utc_str(txt)
                txt = tostring(txt or "")
                local function shift(hh, mm)
                    return string.format("%02d:%02d", ((tonumber(hh) or 0) + 8) % 24, tonumber(mm) or 0)
                end
                for _, sp in ipairs({
                    { p = "至", s = "至" }, { p = "到", s = "到" },
                    { p = "–", s = "-" }, { p = "—", s = "-" },
                    { p = "~", s = "~" }, { p = "%-", s = "-" },
                }) do
                    txt = txt:gsub("([Uu][Tt][Cc])%s*(%d%d?):(%d%d)%s*" .. sp.p .. "%s*(%d%d?):(%d%d)",
                        function(_, h1, m1, h2, m2)
                            return string.format("%s %s %s (UTC+8)", shift(h1, m1), sp.s, shift(h2, m2))
                        end)
                    txt = txt:gsub("(%d%d?):(%d%d)%s*" .. sp.p .. "%s*(%d%d?):(%d%d)%s*([Uu][Tt][Cc])([^%+%-]?)",
                        function(h1, m1, h2, m2, _, tail)
                            if tail == "+" or tail == "-" then return nil end
                            return string.format("%s %s %s (UTC+8)%s", shift(h1, m1), sp.s, shift(h2, m2), tail)
                        end)
                end
                txt = txt:gsub("([Uu][Tt][Cc])%s*(%d%d?):(%d%d)",
                    function(_, hh, mm) return shift(hh, mm) .. " (UTC+8)" end)
                txt = txt:gsub("(%d%d?):(%d%d)%s*([Uu][Tt][Cc])([^%+%-]?)",
                    function(hh, mm, _, tail)
                        if tail == "+" or tail == "-" then return nil end
                        return shift(hh, mm) .. " (UTC+8)" .. tail
                    end)
                return txt
            end
            ttl = fix_utc_str(ttl)
            obj_sum = fix_utc_str(obj_sum)
            local block = { string.format("[%s] %s · %s", tstr, plabel, klabel) }
            if ttl ~= "" then block[#block + 1] = common.clip(ttl, 80) end
            if obj_sum ~= "" and obj_sum ~= ttl then
                block[#block + 1] = common.clip(obj_sum, 160)
            end
            if r.source_url and r.source_url ~= "" then
                block[#block + 1] = tostring(r.source_url)
            end
            items[#items + 1] = table.concat(block, "\n")
        end
        return items
    end

    -- 姓名、原话和顺序全部从本次消息流回填，模型只选编号和写点评。
    local function quote_items(candidates, messages, scene)
        local items, seen = {}, {}
        for _, q in ipairs(candidates or {}) do
            local ids, used = {}, {}
            for _, id in ipairs(q.msg_ids or {q.msg_id}) do
                local i = tonumber(id)
                if i and messages[i] and not used[i] then
                    ids[#ids + 1], used[i] = i, true
                end
            end
            table.sort(ids)
            local lines, authors, count, name = {}, {}, 0, nil
            for _, i in ipairs(ids) do
                local m = messages[i]
                local text = sources.quote_source_text(messages, i)
                if text and text ~= "" then
                    name = common.strip_wm(m.nickname or "群友")
                    local uid = m.user_id or name
                    if not authors[uid] then count = count + 1; authors[uid] = true end
                    lines[#lines + 1] = scene and (name .. "：" .. text) or text
                end
            end
            local body = table.concat(lines, "\n")
            if ((scene and count >= 2) or (not scene and count == 1)) and not seen[body] then
                seen[body] = true
                local reason = common.strip_wm(tostring(q.reason or ""))
                    :gsub("%[图#%d+[^%]]*%]", "该图片"):gsub("%[转发#%d+[^%]]*%]", "该聊天记录")
                local head = scene and ("🎬 名场面 #" .. (#items + 1) .. "\n")
                    or ("📜 金句 #" .. (#items + 1) .. " · " .. name .. "\n")
                items[#items + 1] = head .. body .. (reason ~= "" and ("\n💡 " .. reason) or "")
            end
        end
        return items
    end

    local function assemble_sections(sec_configs, stats, analysis_data, group_name, group_id, dur_sec, est_tokens, model_name, messages, chat_messages, projects, news_items)
        local sections = {}
        local function emit(key, title, cap, items)
            if cap == 0 then return end
            if cap > 0 and #items > cap then
                local cut = {}
                for i = 1, cap do cut[i] = items[i] end
                items = cut
            end
            if #items > 0 then sections[#sections + 1] = { key = key, title = title, items = items } end
        end

        local top_n = math.max(1, math.floor(common.da_num("top_users_count", 5)))
        local report_ts = (type(stats) == "table" and tonumber(stats.started_at)) or os.time()

        for _, s in ipairs(sec_configs) do
            local items = {}
            if s.key == "overview" then
                items[1] = string.format("🏢 分析群聊: %s (%d)\n📅 统计时间: %s\n💬 消息总量: %d 条\n👥 参与人数: %d 人\n⏰ 最活跃时段: %s",
                    group_name, group_id, os.date("%Y年%m月%d日", report_ts), stats.total_count, stats.user_count, stats.peak_period)
            elseif s.key == "top" then
                if stats.top_users and #stats.top_users > 0 then
                    local lines = {}
                    for idx = 1, math.min(top_n, #stats.top_users) do
                        local u = stats.top_users[idx]
                        lines[#lines + 1] = string.format("👑 Top%d: %s (%d条)", idx, common.strip_wm(u.name), u.count)
                    end
                    items[1] = table.concat(lines, "\n")
                end
            elseif s.key == "ai_monitor" then
                items = fetch_ai_monitor_digest()
            elseif s.key == "stats" then
                items[1] = string.format("🤖 总结模型: %s\n⏱️ 分析耗时: %.1f 秒\n📝 输入字符: ~%d 字\n⚡ 消耗 Token: ~%d tokens",
                    model_name, dur_sec, stats.total_chars or 0, est_tokens)
            elseif s.key == "topics" and type(analysis_data.topics) == "table" then
                local function strip_media_tags(str)
                    local txt = common.strip_wm(tostring(str or ""))
                    return (txt:gsub("%[图#%d+[^%]]*%]", "该图片"):gsub("%[转发#%d+[^%]]*%]", "该聊天记录"))
                end
                for idx, t in ipairs(analysis_data.topics) do
                    local part = (t.participants and t.participants ~= "") and ("参与者: " .. common.strip_wm(t.participants) .. "\n") or ""
                    items[#items + 1] = string.format("【%d】%s\n%s%s", idx, strip_media_tags(t.title or "核心话题"), part, strip_media_tags(t.summary or ""))
                end
            elseif s.key == "scenes" or s.key == "quotes" then
                local scene = s.key == "scenes"
                local candidates = analysis_data[scene and "scenes" or "golden_quotes"]
                items = quote_items(candidates, chat_messages or messages, scene)
            elseif s.key == "titles" and type(analysis_data.user_titles) == "table" then
                local function strip_media_tags(str)
                    local txt = common.strip_wm(tostring(str or ""))
                    return (txt:gsub("%[图#%d+[^%]]*%]", "该图片"):gsub("%[转发#%d+[^%]]*%]", "该聊天记录"))
                end
                for _, u in ipairs(analysis_data.user_titles) do
                    items[#items + 1] = string.format("🎖️ %s —— 获封「%s」\n点评: %s",
                        common.strip_wm(u.user or "群友"),
                        strip_media_tags(u.title or "活跃群友"),
                        strip_media_tags(u.description or "表现优异"))
                end
            elseif s.key == "critique" and type(analysis_data.critique) == "table" then
                local function strip_media_tags(str)
                    local txt = common.strip_wm(tostring(str or ""))
                    return (txt:gsub("%[图#%d+[^%]]*%]", "该图片"):gsub("%[转发#%d+[^%]]*%]", "该聊天记录"))
                end
                local crit = analysis_data.critique
                if type(crit.dimensions) == "table" then
                    for _, d in ipairs(crit.dimensions) do
                        if s.cap > 0 and #items >= s.cap then break end
                        local pct = d.percentage and (tostring(d.percentage) .. "%") or ""
                        items[#items + 1] = string.format("▪ %s [%s]\n%s",
                            strip_media_tags(d.name or "维度"), pct, strip_media_tags(d.comment or ""))
                    end
                end
                if crit.overall_summary and crit.overall_summary ~= "" then
                    items[#items + 1] = "🎯 终极表现总评:\n" .. strip_media_tags(crit.overall_summary)
                end
            elseif s.key == "projects" then
                local proj_imgs_on = common.da_bool("send_project_images", false)
                local seen_proj = {}
                for _, p in ipairs(projects) do
                    local pkey = common.strip_wm(tostring(p.key or p.name or "")):gsub("^%s+", ""):gsub("%s+$", ""):lower()
                    if not p.invalid and (pkey == "" or not seen_proj[pkey]) then
                        if pkey ~= "" then seen_proj[pkey] = true end
                        local pimgs = (proj_imgs_on and type(p.images) == "table" and #p.images > 0) and p.images or nil
                        if p.text and p.text ~= "" then
                            items[#items + 1] = { text = common.strip_wm(p.text), images = pimgs }
                        else
                            local lines = { "📦 " .. common.strip_wm(p.name) }
                            if p.ri then
                                local tline = (p.ri.title and p.ri.title ~= "" and p.ri.title)
                                    or (p.ri.desc_cn and p.ri.desc_cn ~= "" and p.ri.desc_cn) or ""
                                if tline ~= "" then lines[#lines + 1] = "📝 " .. tline end
                                if p.ri.desc_cn and p.ri.desc_cn ~= "" and tline ~= p.ri.desc_cn then
                                    lines[#lines + 1] = p.ri.desc_cn
                                end
                                local body = p.summary
                                if (not body or body == "") and p.ri.summary then body = p.ri.summary end
                                if (not body or body == "") and p.ri.desc_cn then body = p.ri.desc_cn end
                                if body and body ~= "" then lines[#lines + 1] = body end
                            elseif p.summary and p.summary ~= "" then
                                lines[#lines + 1] = p.summary
                            end
                            lines[#lines + 1] = p.url
                            items[#items + 1] = { text = table.concat(lines, "\n"), images = pimgs }
                        end
                    end
                end
                if #items == 0 then items[1] = "今日没有检测到开源项目 / 模型仓库链接" end
            elseif s.key == "news" then
                local n = 0
                for _, e in ipairs(news_items or {}) do
                    n = n + 1
                    local parts = { num_cn(n) .. "、" .. e.title }
                    if e.summary and e.summary ~= "" then parts[#parts + 1] = e.summary end
                    for _, u in ipairs(e.links) do parts[#parts + 1] = u end
                    items[#items + 1] = table.concat(parts, "\n")
                end
            end
            if s.key == "news" and #items > 0 then
                s.title = string.format("%s（%d条）", s.title, #items)
            end
            local cap = (s.key == "critique" and s.cap > 0) and -1 or s.cap
            emit(s.key, s.title, cap, items)
        end
        if stats.analyzed and stats.analyzed < stats.stream_count and #sections > 0 then
            local note = string.format("⚠️ 分片分析覆盖 %d/%d 条有效语料，未覆盖的讨论不计入内容总结。",
                stats.analyzed, stats.stream_count)
            if sections[1].key == "overview" then
                sections[1].items[1] = sections[1].items[1] .. "\n" .. note
            else
                table.insert(sections, 1, {key = "coverage", title = "分析范围", items = {note}})
            end
        end
        return sections
    end

    function M.build_sections_async(stats, analysis_data, group_name, group_id, dur_sec, est_tokens, model_name, messages, chat_messages, precollected, on_done)
        on_done = on_done or function() end
        local projects, articles
        if type(precollected) == "table" and precollected.projects and precollected.articles then
            projects, articles = precollected.projects, precollected.articles
        else
            projects, articles = sources.collect_sources(messages or {})
        end

        local function after_repos()
            local sec_configs = M.parse_sections_config()
            local need_news, news_lim = false, 70
            for _, s in ipairs(sec_configs) do
                if s.key == "news" and s.cap ~= 0 then
                    need_news = true
                    news_lim = (s.cap > 0) and s.cap or ((s.cap == -1) and 200 or 70)
                    break
                end
            end
            if not need_news then
                on_done(assemble_sections(sec_configs, stats, analysis_data, group_name, group_id, dur_sec, est_tokens, model_name, messages, chat_messages, projects, {}))
                return
            end
            local juya_items = fetch_juya_items(type(stats) == "table" and stats.started_at or nil)
            merge_news_async(articles, juya_items, news_lim, function(news_items)
                on_done(assemble_sections(sec_configs, stats, analysis_data, group_name, group_id, dur_sec, est_tokens, model_name, messages, chat_messages, projects, news_items))
            end)
        end

        if common.da_bool("enable_projects", true) and enrich.enrich_repos_async then
            enrich.enrich_repos_async(projects, after_repos, group_id)
        else
            if common.da_bool("enable_projects", true) then enrich.enrich_repos(projects, group_id) end
            after_repos()
        end
    end

    function M.build_sections(stats, analysis_data, group_name, group_id, dur_sec, est_tokens, model_name, messages, chat_messages, precollected)
        local projects, articles
        if type(precollected) == "table" and precollected.projects and precollected.articles then
            projects, articles = precollected.projects, precollected.articles
        else
            projects, articles = sources.collect_sources(messages or {})
        end
        if common.da_bool("enable_projects", true) then enrich.enrich_repos(projects, group_id) end

        local sec_configs = M.parse_sections_config()
        local juya_items, news_items, news_lim = {}, {}, 70
        local need_news = false
        for _, s in ipairs(sec_configs) do
            if s.key == "news" and s.cap ~= 0 then
                need_news = true
                news_lim = (s.cap > 0) and s.cap or ((s.cap == -1) and 200 or 70)
                juya_items = fetch_juya_items()
                break
            end
        end
        if need_news then
            local req, immediate, fallback_list = prepare_news_merge(articles, juya_items, news_lim)
            if not req then
                news_items = immediate or {}
            elseif jn.llm and jn.llm.chat then
                local timeout = math.max(30, common.da_num("llm_timeout", 360))
                local resp, err = jn.llm.chat({
                    { role = "system", content = req.system },
                    { role = "user", content = req.payload },
                }, { timeout = timeout })
                local obj = (not err and resp and resp ~= "") and common.decode_llm_json(resp, "新闻合并") or nil
                news_items = parse_merged_news_obj(obj, err, fallback_list, req)
            else
                news_items = fallback_list()
            end
        end
        return assemble_sections(sec_configs, stats, analysis_data, group_name, group_id, dur_sec, est_tokens, model_name, messages, chat_messages, projects, news_items)
    end

    local function item_text(item)
        if type(item) == "table" then return tostring(item.text or "") end
        return tostring(item or "")
    end

    local function item_images(item)
        if type(item) == "table" and type(item.images) == "table" then return item.images end
        return nil
    end

    local function node_payload(text, images)
        if not images or #images == 0 then return text end
        local segs = { { type = "text", data = { text = text } } }
        for _, u in ipairs(images) do segs[#segs + 1] = { type = "image", data = { file = u } } end
        return segs
    end

    local send_queue, send_pump_scheduled, last_send_at = {}, false, 0

    local function get_send_interval()
        return math.max(0, common.da_num("send_interval", 15))
    end

    local function send_onebot_msg_raw(target_type, target_id, payload)
        if target_type == "group" then
            return jn.onebot11.send_group_msg(target_id, payload)
        end
        return jn.onebot11.send_private_msg(target_id, payload)
    end

    local function prepend_tasks(tasks, at_idx)
        local base = at_idx or 1
        for i = 1, #tasks do
            table.insert(send_queue, base + i - 1, tasks[i])
        end
    end

    local function send_onebot_forward_sync(target_type, target_id, nodes)
        local res, err
        if target_type == "group" then
            if not jn.onebot11.send_group_forward_msg_sync then return nil, "no_forward_api" end
            res, err = jn.onebot11.send_group_forward_msg_sync(target_id, nodes)
        else
            if not jn.onebot11.send_private_forward_msg_sync then return nil, "no_forward_api" end
            res, err = jn.onebot11.send_private_forward_msg_sync(target_id, nodes)
        end
        if err == nil then last_send_at = os.time() end
        return res, err
    end

    local function nodes_text_only(nodes, uin, name)
        local out = {}
        for _, n in ipairs(nodes) do
            local c = n.content
            if type(c) == "table" then
                local parts = {}
                for _, seg in ipairs(c) do
                    if type(seg) == "table" and seg.type == "text"
                        and type(seg.data) == "table" and seg.data.text and seg.data.text ~= "" then
                        parts[#parts + 1] = tostring(seg.data.text)
                    end
                end
                out[#out + 1] = { user_id = uin, nickname = name, content = table.concat(parts, "\n") }
            else
                out[#out + 1] = n
            end
        end
        return out
    end

    local function nodes_to_text_parts(nodes)
        local parts = {}
        for _, n in ipairs(nodes or {}) do
            local c = n.content
            if type(c) == "string" and c ~= "" then
                parts[#parts + 1] = c
            elseif type(c) == "table" then
                for _, seg in ipairs(c) do
                    if type(seg) == "table" and seg.type == "text"
                        and type(seg.data) == "table" and seg.data.text and seg.data.text ~= "" then
                        parts[#parts + 1] = tostring(seg.data.text)
                    end
                end
            end
        end
        return parts
    end

    local function queue_text_chunks(target_type, target_id, parts, send_first_now)
        local chunks = chunk_text(table.concat(parts, "\n\n"), 1500)
        if #chunks == 0 then return 0, 0 end
        local start_i, sent_now = 1, 0
        if send_first_now then
            local _, err = send_onebot_msg_raw(target_type, target_id, chunks[1])
            last_send_at = os.time()
            if err == nil then sent_now = 1 end
            start_i = 2
        end
        local rem = {}
        for i = start_i, #chunks do
            rem[#rem + 1] = {
                kind = "text",
                target_type = target_type,
                target_id = target_id,
                payload = chunks[i],
            }
        end
        if #rem > 0 then
            prepend_tasks(rem, 1)
        end
        return sent_now + #rem, #rem
    end

    local function build_forward_nodes(secs, uin, name)
        local nodes = {}
        local function push(c)
            nodes[#nodes + 1] = { user_id = uin, nickname = name, content = c }
        end
        for _, s in ipairs(secs or {}) do
            if #(s.items or {}) == 1 then
                local it = s.items[1]
                push(node_payload(s.title .. "\n" .. item_text(it), item_images(it)))
            elseif #(s.items or {}) > 1 then
                push(s.title)
                for _, item in ipairs(s.items) do
                    push(node_payload(item_text(item), item_images(item)))
                end
            end
        end
        return nodes
    end

    local function nodes_have_images(nodes)
        for _, n in ipairs(nodes or {}) do
            if type(n.content) == "table" then
                for _, seg in ipairs(n.content) do
                    if type(seg) == "table" and seg.type == "image" then return true end
                end
            end
        end
        return false
    end

    local function is_fatal_forward_err(ferr)
        local e = tostring(ferr or "")
        return e == "no_forward_api" or e:find("no active connection", 1, true) ~= nil
    end

    local function try_forward_batch(target_type, target_id, secs, uin, name, label)
        local nodes = build_forward_nodes(secs, uin, name)
        if #nodes == 0 then return false, "empty_nodes" end
        local _, ferr = send_onebot_forward_sync(target_type, target_id, nodes)
        if ferr == nil then return true, nil end

        if nodes_have_images(nodes) then
            local text_nodes = nodes_text_only(nodes, uin, name)
            if #text_nodes > 0 then
                local _, ferr2 = send_onebot_forward_sync(target_type, target_id, text_nodes)
                if ferr2 == nil then
                    jn.log.warn("[" .. common.PLUGIN_NAME .. "] " .. label .. "合并转发带图失败，已降级为纯文本合并转发（不外层补图）: " .. tostring(ferr))
                    return true, nil
                end
                ferr = ferr2
            end
        end
        return false, ferr
    end

    local function estimate_sec_bytes(sec)
        local bytes = #(sec.title or "") + 64
        for _, it in ipairs(sec.items or {}) do
            bytes = bytes + #item_text(it) + 64
        end
        return bytes
    end

    local function slice_section(sec, s_idx, e_idx)
        local sub = {}
        local total = #(sec.items or {})
        local last_idx = math.min(e_idx, total)
        for i = s_idx, last_idx do
            sub[#sub + 1] = sec.items[i]
        end
        local title = sec.title
        if s_idx > 1 or last_idx < total then
            if s_idx == last_idx then
                title = string.format("%s (%d/%d)", tostring(sec.title or ""), s_idx, total)
            else
                title = string.format("%s (%d-%d/%d)", tostring(sec.title or ""), s_idx, last_idx, total)
            end
        end
        return { key = sec.key, title = title, items = sub }
    end

    local function pick_slice_end(sec, start_idx, max_bytes, max_nodes)
        local items = sec.items or {}
        local total = #items
        if start_idx >= total then return total end
        if not max_bytes and not max_nodes then return total end

        local budget = max_bytes and math.max(1, max_bytes) or math.huge
        local node_lim = max_nodes and math.max(2, max_nodes) or math.huge
        local cur_bytes = #(sec.title or "") + 64
        local cur_nodes = 1
        local chosen = start_idx
        for i = start_idx, total do
            local ib = #item_text(items[i]) + 64
            local next_b = cur_bytes + ib
            local next_n = cur_nodes + 1
            if i > start_idx and (next_b > budget or next_n > node_lim) then
                break
            end
            cur_bytes = next_b
            cur_nodes = next_n
            chosen = i
        end
        return chosen
    end

    local execute_task

    local function execute_forward_slice(task)
        local sec = task.sec
        local total = #(sec.items or {})
        if total == 0 then return true, 0 end
        local s = math.max(1, task.start_idx or 1)
        local e = math.min(total, task.end_idx or total)
        local max_bytes = task.max_bytes
        local max_nodes = task.max_nodes
        local ok_bytes = task.ok_bytes
        local ok_nodes = task.ok_nodes

        while true do
            local sub_sec = slice_section(sec, s, e)
            local ok, ferr = try_forward_batch(task.target_type, task.target_id, { sub_sec }, task.uin, task.name, sub_sec.title)
            if ok then
                local cur_bytes = estimate_sec_bytes(sub_sec)
                local cur_nodes = #build_forward_nodes({ sub_sec }, task.uin, task.name)
                ok_bytes = math.max(ok_bytes or 0, cur_bytes)
                ok_nodes = math.max(ok_nodes or 0, cur_nodes)
                if e < total then
                    local next_s = e + 1
                    local target_bytes = max_bytes and math.min(max_bytes - 1, math.max(ok_bytes, math.floor(max_bytes * 0.75))) or nil
                    local target_nodes = max_nodes and math.min(max_nodes - 1, math.max(ok_nodes, math.floor(max_nodes * 0.8))) or nil
                    local next_e = pick_slice_end(sec, next_s, target_bytes, target_nodes)
                    prepend_tasks({ {
                        kind = "forward_slice",
                        target_type = task.target_type,
                        target_id = task.target_id,
                        sec = sec,
                        start_idx = next_s,
                        end_idx = next_e,
                        uin = task.uin,
                        name = task.name,
                        max_bytes = max_bytes,
                        max_nodes = max_nodes,
                        ok_bytes = ok_bytes,
                        ok_nodes = ok_nodes,
                    } }, 1)
                end
                return true, 1
            end

            if is_fatal_forward_err(ferr) then
                local remain_sec = slice_section(sec, s, total)
                jn.log.warn("[" .. common.PLUGIN_NAME .. "] " .. tostring(sec.title) .. " 合并转发遇到连接/接口错误，改用合并文本: " .. tostring(ferr))
                local nodes = build_forward_nodes({ remain_sec }, task.uin, task.name)
                local cnt = queue_text_chunks(task.target_type, task.target_id, nodes_to_text_parts(nodes), true)
                return cnt > 0, cnt
            end

            local failed_bytes = estimate_sec_bytes(sub_sec)
            local failed_nodes = #build_forward_nodes({ sub_sec }, task.uin, task.name)
            if e > s then
                max_bytes = max_bytes and math.min(max_bytes, failed_bytes) or failed_bytes
                max_nodes = max_nodes and math.min(max_nodes, failed_nodes) or failed_nodes
                local mid = s + math.floor((e - s) / 2)
                jn.log.warn(string.format("[%s] 板块「%s」(%d-%d/%d) 合并转发失败(%s)，拆分为先发第 %d-%d 条，其余从第 %d 条续发",
                    common.PLUGIN_NAME, tostring(sec.key or sec.title), s, e, total, tostring(ferr), s, mid, mid + 1))
                e = mid
            else
                jn.log.warn(string.format("[%s] 板块「%s」单条 (%d/%d) 合并转发仍失败，该条降级纯文本: %s",
                    common.PLUGIN_NAME, tostring(sec.key or sec.title), s, total, tostring(ferr)))
                local nodes = build_forward_nodes({ sub_sec }, task.uin, task.name)
                local cnt, extra_q = queue_text_chunks(task.target_type, task.target_id, nodes_to_text_parts(nodes), true)
                if s < total then
                    local next_s = s + 1
                    local target_bytes = task.max_bytes and math.max(ok_bytes or 0, math.floor(task.max_bytes * 0.75)) or nil
                    local target_nodes = task.max_nodes and math.max(ok_nodes or 0, math.floor(task.max_nodes * 0.8)) or nil
                    local next_e = pick_slice_end(sec, next_s, target_bytes, target_nodes)
                    prepend_tasks({ {
                        kind = "forward_slice",
                        target_type = task.target_type,
                        target_id = task.target_id,
                        sec = sec,
                        start_idx = next_s,
                        end_idx = next_e,
                        uin = task.uin,
                        name = task.name,
                        max_bytes = task.max_bytes,
                        max_nodes = task.max_nodes,
                        ok_bytes = ok_bytes,
                        ok_nodes = ok_nodes,
                    } }, extra_q + 1)
                end
                return cnt > 0, cnt
            end
        end
    end

    local function execute_forward_batch(task)
        local secs = task.secs or {}
        if #secs == 0 then return true, 0 end
        local ok, ferr = try_forward_batch(task.target_type, task.target_id, secs, task.uin, task.name, task.label or "分段日报")
        if ok then return true, 1 end

        if is_fatal_forward_err(ferr) then
            jn.log.warn("[" .. common.PLUGIN_NAME .. "] " .. tostring(task.label or "分段日报") .. " 合并转发遇到连接/接口错误，改用合并文本: " .. tostring(ferr))
            local nodes = build_forward_nodes(secs, task.uin, task.name)
            local cnt = queue_text_chunks(task.target_type, task.target_id, nodes_to_text_parts(nodes), true)
            return cnt > 0, cnt
        end

        if #secs > 1 then
            jn.log.warn("[" .. common.PLUGIN_NAME .. "] " .. tostring(task.label or "分段日报") .. " 合并转发失败(" .. tostring(ferr) .. ")，继续按板块拆卡转发")
            local sub_tasks = {}
            local start_idx = 1
            if #secs > 2 and secs[1].key == "overview" and secs[2].key == "top" then
                sub_tasks[#sub_tasks + 1] = {
                    kind = "forward_batch",
                    target_type = task.target_type,
                    target_id = task.target_id,
                    secs = { secs[1], secs[2] },
                    uin = task.uin,
                    name = task.name,
                    label = "概况与主力军",
                }
                start_idx = 3
            end
            for i = start_idx, #secs do
                local s = secs[i]
                sub_tasks[#sub_tasks + 1] = {
                    kind = "forward_batch",
                    target_type = task.target_type,
                    target_id = task.target_id,
                    secs = { s },
                    uin = task.uin,
                    name = task.name,
                    label = tostring(s.title or s.key),
                }
            end
            local prev_len = #send_queue
            local first_ok, first_cnt = execute_task(sub_tasks[1])
            if #sub_tasks > 1 then
                local rest = {}
                for i = 2, #sub_tasks do rest[#rest + 1] = sub_tasks[i] end
                local insert_at = (#send_queue - prev_len) + 1
                prepend_tasks(rest, insert_at)
            end
            return first_ok, first_cnt
        end

        local single = secs[1]
        return execute_forward_slice({
            kind = "forward_slice",
            target_type = task.target_type,
            target_id = task.target_id,
            sec = single,
            start_idx = 1,
            end_idx = #(single.items or {}),
            uin = task.uin,
            name = task.name,
        })
    end

    execute_task = function(task)
        if task.kind == "forward_batch" then
            return execute_forward_batch(task)
        elseif task.kind == "forward_slice" then
            return execute_forward_slice(task)
        end
        local _, err = send_onebot_msg_raw(task.target_type, task.target_id, task.payload)
        last_send_at = os.time()
        return err == nil, (err == nil and 1 or 0)
    end

    local function drain_send_queue_sync()
        local extra = 0
        while #send_queue > 0 do
            local task = table.remove(send_queue, 1)
            local _, cnt = execute_task(task)
            extra = extra + (cnt or 0)
        end
        return extra
    end

    local function schedule_send_pump()
        if send_pump_scheduled or #send_queue == 0 then return 0 end
        local interval = get_send_interval()
        local elapsed = os.time() - last_send_at
        if interval <= 0 or last_send_at == 0 or elapsed >= interval then
            return M.pump_send_queue()
        end
        if jn.timer and jn.timer.after then
            send_pump_scheduled = true
            jn.timer.after(math.max(1, interval - elapsed), { action = "report_send_pump" })
            return 0
        else
            return drain_send_queue_sync()
        end
    end

    function M.pump_send_queue()
        send_pump_scheduled = false
        if #send_queue == 0 then return 0 end
        local interval = get_send_interval()
        local elapsed = os.time() - last_send_at
        if interval > 0 and last_send_at > 0 and elapsed < interval then
            schedule_send_pump()
            return 0
        end
        if interval <= 0 or not (jn.timer and jn.timer.after) then
            return drain_send_queue_sync()
        end
        local task = table.remove(send_queue, 1)
        local _, cnt = execute_task(task)
        if #send_queue > 0 then
            schedule_send_pump()
        end
        return cnt or 0
    end

    local function send_onebot_msg(target_type, target_id, payload)
        local interval = get_send_interval()
        local elapsed = os.time() - last_send_at
        if #send_queue == 0 and (interval <= 0 or last_send_at == 0 or elapsed >= interval) then
            local res, err = send_onebot_msg_raw(target_type, target_id, payload)
            last_send_at = os.time()
            return res, err
        end
        send_queue[#send_queue + 1] = {
            kind = "text",
            target_type = target_type,
            target_id = target_id,
            payload = payload,
        }
        schedule_send_pump()
        return true, nil
    end

    local function filter_sections(secs, pred)
        local out = {}
        for _, s in ipairs(secs or {}) do
            if pred(s) then out[#out + 1] = s end
        end
        return out
    end

    local PERIPHERAL_KEYS = { projects = true, ai_monitor = true, news = true }
    local PERSONA_KEYS = { titles = true, critique = true }

    local function build_category_batches(sections, target_type, target_id, uin, name)
        local stats_secs = filter_sections(sections, function(s) return s.key == "stats" end)
        local body_secs = filter_sections(sections, function(s) return s.key ~= "stats" end)
        local head_secs = filter_sections(body_secs, function(s) return s.key == "overview" or s.key == "top" end)
        local topic_secs = filter_sections(body_secs, function(s) return s.key == "topics" end)
        local quote_secs = filter_sections(body_secs, function(s) return s.key == "quotes" end)
        local persona_secs = filter_sections(body_secs, function(s) return PERSONA_KEYS[s.key] end)
        local peripheral_secs = filter_sections(body_secs, function(s) return PERIPHERAL_KEYS[s.key] end)
        local other_secs = filter_sections(body_secs, function(s)
            return s.key ~= "overview" and s.key ~= "top" and s.key ~= "topics" and s.key ~= "quotes"
                and not PERSONA_KEYS[s.key] and not PERIPHERAL_KEYS[s.key]
        end)

        local batches = {}
        local function push_batch(secs, label)
            if #secs == 0 then return end
            batches[#batches + 1] = {
                kind = "forward_batch",
                target_type = target_type,
                target_id = target_id,
                secs = secs,
                uin = uin,
                name = name,
                label = label,
            }
        end

        if #head_secs > 0 or #topic_secs > 0 then
            local combined = {}
            for _, s in ipairs(head_secs) do combined[#combined + 1] = s end
            for _, s in ipairs(topic_secs) do combined[#combined + 1] = s end
            local lbl = (#head_secs > 0 and #topic_secs > 0) and "概况与核心话题"
                or (#topic_secs > 0 and "今日核心话题" or "群聊概况")
            push_batch(combined, lbl)
        end
        if #quote_secs > 0 then
            push_batch(quote_secs, "群圣经/高光发言")
        end
        for _, s in ipairs(other_secs) do
            push_batch({ s }, tostring(s.title or s.key))
        end
        if #persona_secs > 0 then
            push_batch(persona_secs, "群友头衔与人设点评")
        end
        if #peripheral_secs > 0 then
            push_batch(peripheral_secs, "项目/AI监控/新闻")
        end
        if #stats_secs > 0 then
            if #batches > 0 and #persona_secs > 0 and #peripheral_secs == 0 then
                batches[#batches].secs[#batches[#batches].secs + 1] = stats_secs[1]
            elseif #batches > 0 and #peripheral_secs > 0 then
                batches[#batches].secs[#batches[#batches].secs + 1] = stats_secs[1]
            else
                push_batch(stats_secs, "分析统计")
            end
        end
        return batches
    end

    local function enqueue_and_dispatch(head_sent, pending_tasks)
        local queued_initial = #pending_tasks
        for _, t in ipairs(pending_tasks) do
            send_queue[#send_queue + 1] = t
        end
        local synced = schedule_send_pump()
        if send_pump_scheduled then
            return head_sent + queued_initial
        end
        return head_sent + synced
    end

    local function dispatch_text_fallback_now(target_type, target_id, secs, uin, name)
        local nodes = build_forward_nodes(secs, uin, name)
        local total, extra_q = queue_text_chunks(target_type, target_id, nodes_to_text_parts(nodes), true)
        local sent_now = total - extra_q
        local synced = schedule_send_pump()
        if send_pump_scheduled then
            return total
        end
        return sent_now + synced
    end

    function M.send_report(sections, target_type, target_id)
        if #sections == 0 then return 0, 0 end
        local mode = tostring(jn.config.get("report_mode") or "forward")

        if mode == "forward" then
            local name = jn.config.get("custom_sender_name")
            if not name or name == "" then
                local nick = "Bot"
                if jn.onebot11.get_login_info then
                    local info = jn.onebot11.get_login_info()
                    if info and info.nickname and info.nickname ~= "" then nick = tostring(info.nickname) end
                end
                name = nick .. "·群聊日报"
            end
            local uin = get_bot_uin()
            if uin <= 0 then uin = 1772023368 end
            local total_nodes = #build_forward_nodes(sections, uin, name)

            -- 0 级：先试整包一次发出
            local ok0, ferr0 = try_forward_batch(target_type, target_id, sections, uin, name, "整份日报")
            if ok0 then return 1, total_nodes end
            if is_fatal_forward_err(ferr0) then
                jn.log.warn("[" .. common.PLUGIN_NAME .. "] 整包合并转发失败(" .. tostring(ferr0) .. ")，改用合并文本")
                return dispatch_text_fallback_now(target_type, target_id, sections, uin, name), total_nodes
            end

            local news_secs = filter_sections(sections, function(s) return s.key == "news" end)
            local non_news = filter_sections(sections, function(s) return s.key ~= "news" end)
            local peripheral = filter_sections(sections, function(s) return PERIPHERAL_KEYS[s.key] end)
            local has_proj_or_mon = false
            for _, s in ipairs(peripheral) do
                if s.key == "projects" or s.key == "ai_monitor" then has_proj_or_mon = true; break end
            end
            local chat_all = filter_sections(sections, function(s) return not PERIPHERAL_KEYS[s.key] end)
            local persona_secs = filter_sections(sections, function(s) return PERSONA_KEYS[s.key] end)
            local core_talk = filter_sections(sections, function(s) return not PERIPHERAL_KEYS[s.key] and not PERSONA_KEYS[s.key] end)

            -- 第一级分类拆：先分离「今日新闻」
            if #news_secs > 0 and #non_news > 0 then
                local ok_main, ferr_main = try_forward_batch(target_type, target_id, non_news, uin, name, "主报告(分离新闻)")
                if ok_main then
                    jn.log.warn("[" .. common.PLUGIN_NAME .. "] 整包合并转发失败(" .. tostring(ferr0) .. ")，已触发一级分类拆分：主报告与今日新闻分卡转发")
                    return enqueue_and_dispatch(1, { {
                        kind = "forward_batch", target_type = target_type, target_id = target_id,
                        secs = news_secs, uin = uin, name = name, label = "今日新闻",
                    } }), total_nodes
                end
                ferr0 = ferr_main
            end

            -- 第二级分类拆：分离「开源项目 / AI 重置监控 / 新闻」
            if has_proj_or_mon and #chat_all > 0 then
                local ok_chat, ferr_chat = try_forward_batch(target_type, target_id, chat_all, uin, name, "核心+人设点评(分离项目/重置/新闻)")
                if ok_chat then
                    jn.log.warn("[" .. common.PLUGIN_NAME .. "] 触发二级分类拆分（群聊分析 vs 项目/重置/新闻）: " .. tostring(ferr0))
                    return enqueue_and_dispatch(1, { {
                        kind = "forward_batch", target_type = target_type, target_id = target_id,
                        secs = peripheral, uin = uin, name = name, label = "开源项目/AI监控/新闻",
                    } }), total_nodes
                end
                ferr0 = ferr_chat
            end

            -- 第三级分类拆：分离「群友头衔(人设) / 质量点评」
            if #persona_secs > 0 and #core_talk > 0 then
                local ok_core, ferr_core = try_forward_batch(target_type, target_id, core_talk, uin, name, "核心讨论(分离头衔/点评)")
                if ok_core then
                    jn.log.warn("[" .. common.PLUGIN_NAME .. "] 触发三级分类拆分（核心讨论 vs 人设头衔/点评/扩展）: " .. tostring(ferr0))
                    local tail = { {
                        kind = "forward_batch", target_type = target_type, target_id = target_id,
                        secs = persona_secs, uin = uin, name = name, label = "群友头衔与人设点评",
                    } }
                    if #peripheral > 0 then
                        tail[#tail + 1] = {
                            kind = "forward_batch", target_type = target_type, target_id = target_id,
                            secs = peripheral, uin = uin, name = name, label = "开源项目/AI监控/新闻",
                        }
                    end
                    return enqueue_and_dispatch(1, tail), total_nodes
                end
                ferr0 = ferr_core
            end

            -- 第四级（分类细拆 + 话题/金句等按条数自大而小续拆）
            jn.log.warn("[" .. common.PLUGIN_NAME .. "] 触发四级细粒度拆卡合并转发（按分类拆 + 超长板块按条数续拆）: " .. tostring(ferr0))
            local batches = build_category_batches(sections, target_type, target_id, uin, name)
            if #batches == 0 then
                return dispatch_text_fallback_now(target_type, target_id, sections, uin, name), total_nodes
            end
            local first_batch = table.remove(batches, 1)
            local prev_len = #send_queue
            local _, first_cnt = execute_task(first_batch)
            if #batches > 0 then
                local insert_at = (#send_queue - prev_len) + 1
                prepend_tasks(batches, insert_at)
            end
            local synced = schedule_send_pump()
            if send_pump_scheduled then
                return (first_cnt or 0) + math.max(0, #send_queue - prev_len), total_nodes
            end
            return (first_cnt or 0) + synced, total_nodes
        end

        local count = 0
        for _, s in ipairs(sections) do
            local n = #s.items
            if mode == "per_section" then
                local lines, images = {}, {}
                for _, item in ipairs(s.items) do
                    lines[#lines + 1] = item_text(item)
                    for _, u in ipairs(item_images(item) or {}) do images[#images + 1] = u end
                end
                local chunks = chunk_text(s.title .. "\n" .. table.concat(lines, "\n\n"), 1500)
                for i, chunk in ipairs(chunks) do
                    send_onebot_msg(target_type, target_id,
                        i == #chunks and node_payload(chunk, images) or chunk)
                    count = count + 1
                end
            else
                for i, item in ipairs(s.items) do
                    local head = (n > 1) and string.format("%s (%d/%d)\n", s.title, i, n) or (s.title .. "\n")
                    send_onebot_msg(target_type, target_id, node_payload(head .. item_text(item), item_images(item)))
                    count = count + 1
                end
            end
        end
        return count, count
    end

    function M.persist_report(group_id, target_id, sections, mode, node_count, report_date)
        local flat = {}
        for _, sec in ipairs(sections or {}) do
            flat[#flat + 1] = "## " .. tostring(sec.title or sec.key or "")
            for _, item in ipairs(sec.items or {}) do
                flat[#flat + 1] = item_text(item)
            end
        end
        local content = table.concat(flat, "\n")
        local ok_enc, encoded = pcall(jn.json.encode, sections)
        if not ok_enc then encoded = "" end
        local date_str = (type(report_date) == "string" and report_date:match("^%d%d%d%d%-%d%d%-%d%d$"))
            and report_date or os.date("%Y-%m-%d")
        local _, err = jn.database.exec([[INSERT INTO ]] .. common.TABLE_REPORTS .. [[
            (group_id, target_id, report_date, mode, section_count, node_count, sections, content)
            VALUES (?, ?, CAST(? AS DATE), ?, ?, ?, ?, ?)
        ]], { group_id, target_id, date_str, tostring(mode), #sections, node_count or 0,
              tostring(encoded or ""), content })
        if err then
            jn.log.error("[" .. common.PLUGIN_NAME .. "] 日报持久化失败: " .. tostring(err))
        else
            jn.log.info(string.format("[%s] 日报已落库 group=%d 板块=%d 字符=%d",
                common.PLUGIN_NAME, group_id, #sections, #content))
        end
    end

    return M
end
