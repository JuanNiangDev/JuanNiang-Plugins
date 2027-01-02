-- 橘鸦同一期有两种正文格式。RSS 以 h3 切新闻，网页用 section 包裹。
return function()
local M = {}

local ENT = { amp = "&", lt = "<", gt = ">", quot = "\"", apos = "'", nbsp = " " }

local function unescape(s)
    if not s or s == "" then return "" end
    s = s:gsub("&#(%d+);", function(d)
        local n = tonumber(d)
        if not n or n > 127 then return "" end
        return string.char(n)
    end)
    s = s:gsub("&#[xX](%x+);", function(h)
        local n = tonumber(h, 16)
        if not n or n > 127 then return "" end
        return string.char(n)
    end)
    s = s:gsub("&(%a+);", function(e) return ENT[e] or "" end)
    return s
end

local function norm_ws(s)
    s = tostring(s or ""):gsub("%s+", " ")
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- 去标签：先删展开按钮（其文本是「…」「−」），再删其余标签
local function strip_tags(s)
    if not s or s == "" then return "" end
    s = s:gsub("<button[^>]->.-</button>", " ")
    s = s:gsub("<[^>]->", "")
    return unescape(s)
end

local function clean(s) return norm_ws(strip_tags(s)) end

local function xml_value(s)
    return s:match("^%s*<!%[CDATA%[(.-)%]%]>%s*$") or unescape(s)
end

-- 只选择配置的期号链接。不能假定 RSS 第一项就是当天。
function M.from_feed(xml, expected)
    for item in xml:gmatch("<item[^>]*>(.-)</item>") do
        local link = norm_ws(xml_value(item:match("<link>(.-)</link>") or ""))
        if link:gsub("/$", "") == expected:gsub("/$", "") then
            return xml_value(item:match("<content:encoded[^>]*>(.-)</content:encoded>")
                or item:match("<description>(.-)</description>") or "")
        end
    end
end

-- 从 <h2> 切分类；返回 {{name=, body=}}
local function split_categories(html)
    local cats, prev_end, prev_name = {}, nil, nil
    local init = 1
    while true do
        local s, e, name = html:find("<h2[^>]->(.-)</h2>", init)
        if not s then break end
        if prev_end then
            cats[#cats + 1] = { name = clean(prev_name), body = html:sub(prev_end, s - 1) }
        end
        prev_end, prev_name = e + 1, name
        init = e + 1
    end
    if prev_end then cats[#cats + 1] = { name = clean(prev_name), body = html:sub(prev_end) } end
    return cats
end

local function parse_item(seg)
    local it = { links = {}, seen = {} }
    local href, ttl = seg:match('<h3[^>]->%s*<a href="([^"]+)"[^>]->(.-)</a>')
    it.url = unescape(href or "")
    it.title = clean(ttl or "")
    if it.title == "" then return nil end

    local q = seg:match("<blockquote>(.-)</blockquote>")
    it.summary = clean(q or "")
    local d = seg:match('<div class="news%-body%-content">(.-)</div>')
    if d then
        it.detail = clean(d)
    else
        local paragraphs = {}
        local body = seg:gsub("<blockquote>.-</blockquote>", "")
        for p in body:gmatch("<p[^>]*>(.-)</p>") do
            local line = clean(p)
            if line ~= "" and line ~= "相关链接：" then paragraphs[#paragraphs + 1] = line end
        end
        it.detail = table.concat(paragraphs, "\n")
    end

    local function add_link(u, text)
        u = unescape(u)
        if u == "" or it.seen[u] then return end
        it.seen[u] = true
        local label = norm_ws(text or "")
        if label == "" then
            label = u:gsub("^https?://", ""):gsub("/$", "")
        end
        it.links[#it.links + 1] = { url = u, text = label }
    end

    -- 配图（正文里的 <img src>，站点用的是绝对地址 assets.juya.uk）
    it.images = {}
    local iseen = {}
    for img in seg:gmatch('<img[^>]-src="([^"]+)"') do
        if img ~= "" and not iseen[img] then
            iseen[img] = true
            it.images[#it.images + 1] = unescape(img)
        end
    end

    -- 主链排最前，其余按出现顺序
    if it.url ~= "" then add_link(it.url, it.title) end
    for u, text in seg:gmatch('<a[^>]-href="(https?://[^"]+)"[^>]->(.-)</a>') do
        add_link(u, clean(text))
    end
    return it
end

-- 解析一期页面 → {{name=分类, items={{title,url,summary,detail,links}}}}
function M.parse_issue(html)
    local out = {}
    for _, c in ipairs(split_categories(html)) do
        local items = {}
        if c.name ~= "概览" then
            local page = c.body:find('class="news%-item"')
            local function append(segment)
                local it = parse_item(segment)
                if it then items[#items + 1] = it end
            end
            if page then
                for segment in c.body:gmatch('<section class="news%-item">(.-)</section>') do append(segment) end
            else
                local start = c.body:find("<h3")
                while start do
                    local next_start = c.body:find("<h3", start + 3)
                    local segment = c.body:sub(start, next_start and next_start - 1 or -1)
                    append(segment:match("^(.-)<hr[^>]*>") or segment)
                    start = next_start
                end
            end
        end
        if #items > 0 then out[#out + 1] = { name = c.name, items = items } end
    end
    return out
end

return M
end
