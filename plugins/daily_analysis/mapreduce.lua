-- 每条消息只属于一个核心区。相邻片和跨片回复仅补充阅读上下文。
return function(jn, common, prompts)
    local M = {}

    local PLUGIN_NAME = common.PLUGIN_NAME

    local MODERATION_HINTS = {
        "敏感内容", "敏感信息", "敏感词", "安全审核", "内容安全", "违规内容",
        "无法响应您的请求", "content_filter", "data_inspection_failed", "sensitive",
        "inappropriate", "high_risk", "safety policy",
    }

    function M.is_moderation_rejection(resp, err)
        local combined = (tostring(resp or "") .. " " .. tostring(err or "")):lower()
        for _, pat in ipairs(MODERATION_HINTS) do
            if combined:find(pat, 1, true) then return true end
        end
        return false
    end

    local function format_lines(messages)
        local lines, sizes, total = {}, {}, 0
        for i, msg in ipairs(messages) do
            lines[i] = common.format_chat_stream({msg}, i)
            sizes[i] = common.utf8_len(lines[i]) + 1
            total = total + sizes[i]
        end
        return lines, sizes, math.max(0, total - 1)
    end

    local max_draft_messages = 150
    local function partition(messages, sizes, total, target, full)
        local chunks, first = {}, 1
        local budget = full and target or math.max(target, math.ceil(total / 8))
        local limit = full and max_draft_messages or math.huge
        while first <= #messages do
            local last, size = first, sizes[first]
            local best, longest = nil, 59
            while last < #messages and last - first + 1 < limit and size + sizes[last + 1] <= budget do
                if size >= budget * 0.8 or last - first + 1 >= limit * 0.8 then
                    local gap = (messages[last + 1].ts or 0) - (messages[last].ts or 0)
                    if gap >= longest then best, longest = last, gap end
                end
                last = last + 1
                size = size + sizes[last]
            end
            if not full and #chunks == 7 then last = #messages
            elseif last < #messages and best then last = best end
            chunks[#chunks + 1] = { first = first, last = last, depth = 0 }
            first = last + 1
        end
        return chunks
    end

    local function read_window(part, messages, lines, overlap)
        local first, last = part.first, part.last
        -- 隔离拆片时只送入子片本身，避免把已经分开的内容重新引入。
        if part.depth > 0 then return table.concat(lines, "\n", first, last) end
        local lo, hi = math.max(1, first - overlap), math.min(#lines, last + overlap)
        local parents, out = {}, {}
        for i = first, last do
            local p = messages[i].reply_idx
            while p and p < lo and not parents[p] do
                parents[p] = true
                out[#out + 1] = common.clip(lines[p], 200)
                p = messages[p].reply_idx
            end
        end
        for i = lo, hi do
            out[#out + 1] = (i < first or i > last) and common.clip(lines[i], 200) or lines[i]
        end
        return table.concat(out, "\n")
    end

    local function run_with_concurrency(items, concurrency, worker_fn, on_all_done)
        local n = #items
        if n == 0 then
            on_all_done({})
            return
        end
        local results, next_i, in_flight, finished, done_called = {}, 1, 0, 0, false
        local function dispatch_next()
            while in_flight < concurrency and next_i <= n and not done_called do
                local idx = next_i
                next_i = next_i + 1
                in_flight = in_flight + 1
                worker_fn(idx, items[idx], function(res)
                    in_flight = in_flight - 1
                    finished = finished + 1
                    results[idx] = res
                    if finished >= n and not done_called then
                        done_called = true
                        on_all_done(results)
                    else
                        dispatch_next()
                    end
                end)
            end
        end
        dispatch_next()
    end

    local function read_resplit_config()
        local max_depth = math.max(0, math.min(3, math.floor(common.da_num("map_resplit_max_depth", 2))))
        local l1 = math.max(0, math.min(32, math.floor(common.da_num("map_resplit_count", 8))))
        local l2 = math.max(2, math.min(16, math.floor(common.da_num("map_resplit_l2_count", 4))))
        local l3 = math.max(2, math.min(8, math.floor(common.da_num("map_resplit_l3_count", 2))))
        return {
            max_depth = max_depth,
            counts = { [0] = l1, [1] = l2, [2] = l3 },
        }
    end

    local function split(part, cfg)
        local n = part.last - part.first + 1
        local count = math.min(n, cfg.counts[part.depth] or 0)
        if count < 2 or part.depth >= cfg.max_depth then return nil end
        local children = {}
        for i = 1, count do
            children[i] = {
                first = part.first + math.floor((i - 1) * n / count),
                last = part.first + math.floor(i * n / count) - 1,
                depth = part.depth + 1,
            }
        end
        return children
    end

    local per_part = {topics = "topics", quotes = "golden_quotes", scenes = "scenes", titles = "user_titles"}

    -- 核心区互不重叠。只从落点所在的片取稿，避免相邻片把同一段上下文再写一次。
    local function collect_drafts(parts, caps)
        local drafts, seen, categories = {}, {}, {}
        for key, field in pairs(per_part) do
            if caps[key] == -1 then drafts[field] = {} end
        end
        for _, p in ipairs(parts) do
            for field, items in pairs(drafts) do
                local rows = field == "topics" and p.result.events or p.result[field]
                for _, row in ipairs(rows or {}) do
                    local ids = row.ids or row.msg_ids or {}
                    local anchor = tonumber(ids[#ids])
                    local key = field == "user_titles" and row.user or anchor
                    if field == "topics" then
                        key = (row.summary or "") ~= "" and ((row.topic or "") .. "\n" .. row.summary) or nil
                    end
                    if key and (not anchor or (anchor >= p.first and anchor <= p.last)) then
                        local id = field .. ":" .. key
                        if not seen[id] then
                            seen[id] = true
                            if field == "topics" then
                                -- 仅用于全局汇总不可用时，仍按分片给出的大类合并。
                                local title = tostring(row.category or ""):match("^%s*(.-)%s*$")
                                if title == "" then title = row.topic or "核心话题" end
                                local group = categories[title]
                                if not group then
                                    group = {title = title, lines = {}}
                                    categories[title] = group
                                    items[#items + 1] = group
                                end
                                group.lines[#group.lines + 1] = row.summary
                            else
                                items[#items + 1] = row
                            end
                        end
                    end
                end
            end
        end
        for _, group in ipairs(drafts.topics or {}) do
            group.summary, group.lines = table.concat(group.lines, "\n"), nil
        end
        return drafts, next(seen) ~= nil
    end

    function M.run_main_llm_with_fallback(group_id, messages, stats, persona, caps, hooks, on_done)
        local timeout = math.max(30, common.da_num("llm_timeout", 360))
        local threshold = common.da_num("map_reduce_threshold", 50000)
        local target = common.da_num("map_chunk_chars", 35000)
        local overlap = math.max(0, math.floor(common.da_num("map_context", 12)))
        local model = hooks.acquire_provider_slot(common.da_string("text_provider_id", ""))
        local fallback = common.da_string("fallback_text_provider", "")
        local cfg = read_resplit_config()
        local lines, sizes, total = format_lines(messages)
        local full, needs_reduce, reduce_caps = false, false, {}
        for _, key in ipairs({"topics", "quotes", "scenes", "titles", "critique"}) do
            local unlimited = per_part[key] and caps[key] == -1
            if unlimited then full = true end
            if (caps[key] or 0) ~= 0 and (key == "topics" or not unlimited) then
                reduce_caps[key], needs_reduce = caps[key], true
            end
        end
        stats.total_chars = total
        local io_bytes, switched = 0, false
        local function use_fallback()
            if not switched and fallback ~= "" then
                model = hooks.acquire_provider_slot(fallback)
                switched = true
            end
        end

        local function request(system, prompt, tag, cb)
            hooks.touch_watchdog(timeout + 240)
            io_bytes = io_bytes + #prompt
            common.llm_chat_async({
                { role = "system", content = system },
                { role = "user", content = prompt },
            }, { timeout = timeout }, function(resp, err)
                io_bytes = io_bytes + #(resp or "")
                local obj
                if not err and resp and resp ~= "" then
                    obj, err = common.decode_llm_json(resp, tag)
                    if obj and tag == "Map" and type(obj.events) ~= "table" then
                        obj, err = nil, "缺少 events"
                    end
                end
                if obj then return cb(obj) end
                cb(nil, tostring(err or "空响应"), M.is_moderation_rejection(resp, err))
            end)
        end

        local function finish(obj, err)
            on_done(obj, err, math.floor(io_bytes / 2), model)
        end

        local run_maps, drafts, has_drafts
        local function write_report(prompt, direct, retried)
            request(persona, prompt, direct and "单次分析" or "Reduce", function(obj, err, moderated)
                if obj then
                    for field, items in pairs(drafts or {}) do
                        if field ~= "topics" or type(obj.topics) ~= "table" or #obj.topics == 0 then
                            obj[field] = items
                        end
                    end
                    return finish(obj)
                end
                if direct and moderated then
                    local parts = split({first = 1, last = #messages, depth = 0}, cfg)
                    if parts then return run_maps(parts) end
                end
                if retried or moderated then
                    if has_drafts then
                        jn.log.warn("[" .. PLUGIN_NAME .. "] 汇总失败，保留分片成稿：" .. err)
                        return finish(drafts)
                    end
                    return finish(nil, err)
                end
                -- Reduce 失败时沿用已有证据，单次分析失败时也保留整段聊天。
                use_fallback()
                jn.log.warn(string.format("[%s] 群 %d %s 失败，原范围重试：%s",
                    PLUGIN_NAME, group_id, direct and "单次分析" or "Reduce", err))
                write_report(prompt, direct, true)
            end)
        end

        run_maps = function(parts)
            local completed, missed, retries = {}, 0, {}
            local split_budget = math.max(24, #parts * 12)
            local function reduce()
                table.sort(completed, function(a, b) return a.first < b.first end)
                local events = {}
                for _, p in ipairs(completed) do
                    for _, event in ipairs(p.result.events) do events[#events + 1] = event end
                end
                stats.analyzed, stats.stream_count = #messages - missed, #messages
                jn.log.info(string.format("[%s] 群 %d 分片分析覆盖 %d/%d 条，提取 %d 个事件",
                    PLUGIN_NAME, group_id, stats.analyzed, #messages, #events))
                if #completed == 0 then return finish(nil, "全部分片分析失败") end
                drafts, has_drafts = collect_drafts(completed, caps)
                if not needs_reduce then return finish(drafts) end
                write_report(prompts.build_reduce_prompt(events, messages, stats, reduce_caps, persona), false, false)
            end

            -- 每轮完成后才能切换全局 Provider。子片和重试仍共用两路并发。
            local function wave(batch, retrying)
                local children = {}
                run_with_concurrency(batch, 2, function(_, part, done)
                    local window = read_window(part, messages, lines, overlap)
                    local prompt = prompts.build_map_prompt(window, part.first, part.last, caps)
                    request(full and persona or prompts.map_system, prompt, "Map", function(obj, err, moderated)
                        if obj then
                            part.result = obj
                            completed[#completed + 1] = part
                        else
                            local sub = moderated and split_budget > 0 and split(part, cfg)
                            if not moderated and retrying and part.depth == 0 and part.last > part.first then
                                -- 同范围重试仍失败时，二分一次，避免整片因输出过长而丢失。
                                sub = split(part, {max_depth = 1, counts = {[0] = 2}})
                            end
                            if sub then
                                split_budget = split_budget - 1
                                for _, child in ipairs(sub) do children[#children + 1] = child end
                            elseif not moderated and not retrying then
                                retries[#retries + 1] = part
                            else
                                missed = missed + part.last - part.first + 1
                            end
                            jn.log.warn(string.format("[%s] 群 %d Map #%d–%d %s：%s", PLUGIN_NAME,
                                group_id, part.first, part.last,
                                sub and "拆片" or ((moderated or retrying) and "未覆盖" or "待重试"), err))
                        end
                        done(true)
                    end)
                end, function()
                    if #children > 0 then return wave(children, retrying) end
                    if not retrying and #retries > 0 then
                        use_fallback()
                        return wave(retries, true)
                    end
                    reduce()
                end)
            end
            wave(parts, false)
        end

        if (total > threshold and total > target) or (full and #messages > max_draft_messages) then
            run_maps(partition(messages, sizes, total, target, full))
        else
            write_report(prompts.build_analysis_prompt(table.concat(lines, "\n"), stats, caps), true, false)
        end
    end

    return M
end
