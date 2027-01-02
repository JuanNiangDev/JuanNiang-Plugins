-- 先按筛选结果编号，概览和详情共用编号。分片后再折叠，避免超大内层卡片。
return function(jn, cfg)
local M = {}
local bot_id

local function categories(key)
    local set = {}
    local values = jn.config.get(key) or {}
    if type(values) == "string" then
        for v in values:gmatch("[^,]+") do set[v:match("^%s*(.-)%s*$")] = true end
    else
        for _, v in ipairs(values) do set[v] = true end
    end
    return set
end

local function within(i, limit)
    return limit < 0 or i <= limit
end

function M.plan(date, link, html, cats)
    local allow, block = categories("category_allowlist"), categories("category_blocklist")
    local limit = cfg("max_items", -1)
    local links = cfg("include_links", true) and cfg("links_max", 6) or 0
    local images = cfg("include_images", true) and cfg("max_images", -1) or 0
    local header = "橘鸦 AI 早报 " .. date .. "\n" .. link
    local bili = html:match("https?://www%.bilibili%.com/video/BV%w+")
    if bili then header = header .. "\n🎬 哔哩哔哩：" .. bili end
    local nodes, details = {{text = header}}, {}
    for _, cat in ipairs(cats) do
        if (not next(allow) or allow[cat.name]) and not block[cat.name] then
            local overview = {"【" .. cat.name .. "】"}
            for _, it in ipairs(cat.items) do
                local index = #details + 1
                if not within(index, limit) then break end
                local num = "#" .. index .. " "
                overview[#overview + 1] = num .. it.title
                local lines = {num .. overview[1] .. it.title}
                if it.summary ~= "" then lines[#lines + 1] = it.summary end
                if it.detail ~= "" and it.detail ~= it.summary then lines[#lines + 1] = it.detail end
                for i, ref in ipairs(it.links) do
                    if within(i, links) then lines[#lines + 1] = ref.url end
                end
                local node = {text = table.concat(lines, "\n"), category = cat.name, images = {}}
                for i, url in ipairs(it.images) do
                    if within(i, images) then node.images[#node.images + 1] = url end
                end
                details[index] = node
            end
            if #overview > 1 and cfg("include_overview", true) then
                if #nodes == 1 then nodes[2] = {text = "📋 概览"} end
                nodes[#nodes + 1] = {text = table.concat(overview, "\n")}
            end
        end
    end
    if #details == 0 then return nil end
    for _, node in ipairs(details) do nodes[#nodes + 1] = node end
    local size = math.max(1, math.floor(cfg("forward_max_nodes", 80)))
    local plan = {parts = {}, nickname = cfg("node_nickname", "橘鸦·AI早报"),
        fold = cfg("fold_categories", false), forward = cfg("forward", true)}
    for i, node in ipairs(nodes) do
        local idx = math.ceil(i / size)
        local part = plan.parts[idx] or {}
        part[#part + 1] = node
        plan.parts[idx] = part
    end
    return plan
end

function M.forward(plan, part, plain)
    if not bot_id then
        local info = jn.onebot11.get_login_info()
        bot_id = tonumber(info and info.user_id)
    end
    local function node(content)
        return {user_id = bot_id or 0, nickname = plan.nickname, content = content}
    end
    local nodes, previous, nested = {}, nil, nil
    for _, n in ipairs(part) do
        local segs = {{type = "text", data = {text = n.text}}}
        if not plain then
            for _, url in ipairs(n.images or {}) do
                segs[#segs + 1] = {type = "image", data = {file = url}}
            end
        end
        if not plain and plan.fold and n.category then
            if previous ~= n.category then
                nested = {}
                nodes[#nodes + 1] = node(nested)
                previous = n.category
            end
            nested[#nested + 1] = {type = "node", data = node(segs)}
        else
            nodes[#nodes + 1] = node(segs)
        end
    end
    return nodes
end

function M.chunks(part)
    local lines, chunks = {}, {}
    for _, n in ipairs(part) do lines[#lines + 1] = n.text end
    local text = table.concat(lines, "\n\n")
    local pos = 1
    while pos <= #text do
        local last = math.min(pos + 1499, #text)
        if last < #text then
            local newline = text:sub(pos, last):match(".*()\n")
            if newline and newline > 750 then last = pos + newline - 1 end
            while text:byte(last + 1) >= 128 and text:byte(last + 1) < 192 do last = last - 1 end
        end
        chunks[#chunks + 1] = text:sub(pos, last)
        pos = last + 1
    end
    return chunks
end

return M
end
