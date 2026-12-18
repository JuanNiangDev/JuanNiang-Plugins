-- modeldb.lua — Hugging Face / ModelScope 模型、数据集与 Space/Studio 规格、定价与 C-1 卡片渲染

return function(jn)
    local M = {}

    local modeldb = nil
    local function modeldb_load()
        if modeldb then return modeldb end
        local content = jn.file.read("data/modeldb.json")
        if not content then
            jn.log.warn("[model-summary] modeldb.json 读取失败")
            return nil
        end
        local ok, parsed = pcall(jn.json.decode, content)
        if not ok or type(parsed) ~= "table" then
            jn.log.warn("[model-summary] modeldb.json 解析失败")
            return nil
        end
        modeldb = parsed
        return modeldb
    end

    local function norm_key(s)
        if not s then return "" end
        return (s:lower():gsub("[^%w]", ""))
    end

    local SUFFIXES = { "instruct", "chat", "base", "it", "latest", "free", "v1", "v2", "v3" }

    function M.find(hf_id)
        local db = modeldb_load()
        if not db or not db.alias then return nil end
        local function lookup(nk)
            if nk == "" then return nil end
            local key = db.alias[nk]
            if key then return key end
            for _, sfx in ipairs(SUFFIXES) do
                local k2 = db.alias[nk .. sfx]
                if k2 then return k2 end
                if nk:sub(-#sfx) == sfx then
                    k2 = db.alias[nk:sub(1, -#sfx - 1)]
                    if k2 then return k2 end
                end
            end
            return nil
        end
        local key = lookup(norm_key(hf_id))
        if not key then
            local bare = tostring(hf_id):match("([^/]+)$")
            if bare then key = lookup(norm_key(bare)) end
        end
        if not key or not db.models then return nil end
        return db.models[key]
    end

    local function fmt_params_count(n)
        n = tonumber(n)
        if not n or n <= 0 then return nil end
        local function trim0(s) return (s:gsub("%.?0+$", "")) end
        if n >= 1e12 then return trim0(string.format("%.1f", n / 1e12)) .. "T" end
        if n >= 1e11 then return string.format("%.0f", n / 1e9) .. "B" end
        if n >= 1e9 then return trim0(string.format("%.1f", n / 1e9)) .. "B" end
        if n >= 1e8 then return string.format("%.0f", n / 1e6) .. "M" end
        if n >= 1e6 then return trim0(string.format("%.1f", n / 1e6)) .. "M" end
        if n >= 1e4 then return string.format("%.0f", n / 1e3) .. "K" end
        return tostring(n)
    end

    local function params_from_name(name)
        if not name or name == "" then return nil end
        local init = 1
        while true do
            local s, e, num, unit = name:find("(%d+%.?%d*)([BM])", init)
            if not s then return nil end
            local nxt = name:sub(e + 1, e + 1)
            if nxt == "" or not nxt:match("[%w]") then
                local v = tonumber(num)
                if v and v > 0 then
                    return unit == "B" and v * 1e9 or v * 1e6
                end
            end
            init = e + 1
        end
    end

    local function params_from_readme(readme)
        if not readme or readme == "" then return nil end
        for line in readme:sub(1, 6000):gmatch("[^\n]+") do
            local low = line:lower()
            if low:find("param", 1, true) or line:find("参数量", 1, true) or line:find("参数", 1, true) then
                local num, unit = line:match("(%d+%.?%d*)%s*([BMT])")
                local v = tonumber(num)
                if v and v > 0 then
                    if unit == "T" then v = v * 1e12
                    elseif unit == "M" then v = v * 1e6
                    else v = v * 1e9 end
                    return v
                end
            end
        end
        return nil
    end

    local function model_params(e, mi)
        local total, known = nil, false
        local p = e.meta and e.meta.params
        if p then
            local s = fmt_params_count(p)
            if s then total, known = s, true end
        end
        if not known then
            local mp = mi and mi.params
            if mp and mp ~= "" then
                local num = tonumber(mp:match("^([%d%.]+)"))
                if not (mp:match("T$") and num and num > 10) then
                    total, known = tostring(mp), true
                end
            end
        end
        if not known then
            local from_name = params_from_name((e.meta and e.meta.name)
                or ((e.owner or "") .. "/" .. (e.repo or "")))
            if from_name then total, known = fmt_params_count(from_name), true end
        end
        if not known then
            local from_readme = params_from_readme(e.readme)
            if from_readme then total, known = fmt_params_count(from_readme), true end
        end
        if not known then return "—", false end
        local name = (e.meta and e.meta.name) or (e.owner .. "/" .. e.repo)
        local act = name:match("A(%d+%.?%d*)B")
        if act then
            local a = act:gsub("%.0+$", "")
            if a == "" then a = act end
            return total .. "(A" .. a .. "B)", true
        end
        return total, true
    end

    local function fmt_context(n)
        n = tonumber(n)
        if not n or n <= 0 then return "—" end
        if n >= 1000000 then
            local m = n / 1000000
            return string.format("%.1f", m):gsub("%.?0+$", "") .. "M"
        end
        if n >= 1024 then
            return tostring(math.floor((n + 512) / 1024)) .. "k"
        end
        return tostring(n)
    end

    local function clean_num_commas(s)
        local prev
        repeat
            prev = s
            s = s:gsub("(%d),(%d%d%d)", "%1%2")
        until s == prev
        return s
    end

    local function ctx_from_readme(readme)
        if not readme or readme == "" then return nil end
        for line in readme:sub(1, 24000):gmatch("[^\n]+") do
            local low = line:lower()
            local pos = low:find("context", 1, true)
                or low:find("max_position_embeddings", 1, true)
                or low:find("max_model_len", 1, true)
                or line:find("上下文", 1, true)
            if pos then
                local tail = line:sub(pos, math.min(#line, pos + 72))
                local head = line:sub(math.max(1, pos - 40), pos)
                local function parse(seg)
                    seg = clean_num_commas(seg)
                    local wan = seg:match("(%d+%.?%d*)%s*万")
                    if wan then return tonumber(wan) * 10000 end
                    local num, unit = seg:match("(%d+%.?%d*)%s*([kKmM]?)")
                    local v = tonumber(num)
                    if not v then return nil end
                    local u = string.lower(unit or "")
                    if u == "k" then v = v * 1024
                    elseif u == "m" then v = v * 1048576 end
                    if v < 128 then return nil end
                    return v
                end
                local v = parse(tail) or parse(head)
                if v then return v end
            end
        end
        return nil
    end

    local function model_ctx(e, mi)
        local c = tonumber(mi and mi.ctx)
        if c and c > 0 then return c end
        local mc = tonumber(e.meta and e.meta.ctx)
        if mc and mc > 0 then return mc end
        return ctx_from_readme(e.readme)
    end

    local function escape_html(s)
        return (tostring(s or "")
            :gsub("&", "&amp;")
            :gsub("<", "&lt;")
            :gsub(">", "&gt;")
            :gsub('"', "&quot;")
            :gsub("'", "&#39;"))
    end

    local MOD_LABELS = {
        text  = "文本",
        image = "视觉",
        audio = "音频",
        video = "视频",
        pdf   = "PDF",
        tool  = "工具调用",
        ["3d"] = "3D",
    }

    local function fmt_count(n)
        n = tonumber(n)
        if not n or n < 0 then return "0" end
        if n >= 1000000 then
            local m = n / 1000000
            return string.format("%.1f", m):gsub("%.?0+$", "") .. "M"
        end
        if n >= 1000 then
            local k = n / 1000
            if k >= 10 then return string.format("%.0fk", k) end
            return string.format("%.1fk", k)
        end
        return tostring(n)
    end

    local function fmt_price(v)
        v = tonumber(v)
        if not v then return nil end
        if v == 0 then return "免费" end
        if v < 0.01 then return string.format("%.3f", v) end
        if v < 1 then return string.format("%.2f", v) end
        return string.format("%.2f", v)
    end

    local CN_PROVIDERS = {
        deepseek = true, qwen = true, alibaba = true, zhipu = true, chatglm = true, glm = true,
        kimi = true, moonshot = true, doubao = true, volc = true, volcengine = true, baidu = true, hunyuan = true,
        tencent = true, minimax = true, bytedance = true, iflytek = true, xfyun = true, stepfun = true, ernie = true,
        spark = true, ["01ai"] = true, minimaxai = true, iic = true, funaudiollm = true,
    }

    local function is_cn_model(e, mi)
        if mi and mi.cn then return true end
        if mi and mi.pl and mi.pl ~= "" then return true end
        local low = ((e.meta and e.meta.name) or (e.owner .. "/" .. e.repo)):lower()
        for org in pairs(CN_PROVIDERS) do
            if low:find(org, 1, true) then return true end
        end
        return false
    end

    local icon_cache = {}
    local function load_platform_svg(name, fallback)
        if icon_cache[name] ~= nil then return icon_cache[name] end
        local raw = jn.file and jn.file.read and jn.file.read("assets/" .. name)
        local svg = (type(raw) == "string" and raw:find("<svg", 1, true)) and raw:gsub("^%s+", ""):gsub("%s+$", "") or fallback
        icon_cache[name] = svg
        return svg
    end

    -- HF 与 ModelScope / Global 均从本地 assets/*.svg 加载官方彩色矢量图标
    local function platform_badge_html(e)
        if e.kind == "ms" or e.kind == "ms_ai" then
            local lbl = (e.kind == "ms_ai") and "ModelScope Global" or "ModelScope"
            local svg = load_platform_svg("ms.svg",
                '<svg viewBox="0 0 24 24" fill="#624AFF"><path d="M2.667 5.333V8H0v5.333h2.667v-2.666H.5V8.5h2.166v2.166h2.666V8H8V5.333Zm0 8v5.334H8V16H5.333v-2.667Zm13.333-8V8h2.667v2.667h2.666V8.5H23.5v2.166h-2.166v2.666H24V8h-2.667V5.333Zm5.333 8h-2.666V16H16v2.667h5.333zM8 10.667v2.666h2.667v-2.666zm2.667 2.666V16h2.666v-2.667zm2.666 0H16v-2.666h-2.667z"/></svg>')
            return '<span class="official-badge" style="background:#f8fafc;border-color:#dce3ec;color:#1e293b;">'
                .. svg .. '<span>' .. lbl .. '</span></span>'
        end
        local svg = load_platform_svg("hf.svg",
            '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="10" fill="#FFD21E" stroke="#FF9D0B" stroke-width="2"/></svg>')
        return '<span class="official-badge" style="background:#fffbeb;border-color:#fde68a;color:#92400e;">'
            .. svg .. '<span>Hugging Face</span></span>'
    end

    local function avatar_block_html(e, m)
        local initials = tostring(e.owner or "ML"):gsub("[^%w]", ""):sub(1, 2):upper()
        if initials == "" then initials = "ML" end
        local avatar_url = nil
        if m.avatar_src and m.avatar_src ~= "" then
            avatar_url = m.avatar_src
        elseif m.avatar and m.avatar ~= "" then
            avatar_url = m.avatar
        end
        if avatar_url and avatar_url ~= "" then
            return '<div class="avatar-wrap"><span class="avatar-fallback" style="display:none;">' .. escape_html(initials) .. '</span>'
                .. '<img src="' .. escape_html(avatar_url) .. '" onerror="this.style.display=\'none\';this.previousElementSibling.style.display=\'flex\';" alt="avatar"></div>'
        end
        return '<div class="avatar-wrap"><span class="avatar-fallback">' .. escape_html(initials) .. '</span></div>'
    end

    local function infer_category(e, mi)
        local m = e.meta or {}
        if e.sub == "datasets" then return "Dataset · 语料/评测集", "sky" end
        if e.sub == "spaces" or e.sub == "studios" then return "Space · 交互应用", "emerald" end
        local pipe = tostring(m.pipeline or ""):lower()
        local tlow = tostring((e.llm and e.llm.type) or ""):lower()
        if pipe:find("text%-to%-speech") or pipe:find("text%-to%-audio") or tlow:find("tts") or tlow:find("语音合成") then
            return "语音合成 · TTS", "violet"
        end
        if pipe:find("automatic%-speech%-recognition") or tlow:find("asr") or tlow:find("语音识别") then
            return "语音识别 · ASR", "sky"
        end
        if pipe:find("3d") or tlow:find("3d") then
            return "3D 内容生成", "emerald"
        end
        if e.llm and e.llm.type and e.llm.type ~= "" then
            return e.llm.type, ""
        end
        return "AI Model", ""
    end

    local function build_pricing_rows(e, mi)
        local pr = mi and mi.pr or {}
        if #pr == 0 then
            local c = mi and mi.cost
            if type(c) == "table" then
                local ci, co, cc = tonumber(c.input), tonumber(c.output), tonumber(c.cache)
                if ci or co then
                    pr = { { cur = "USD", tier = "standard", input = ci, output = co, cache = cc } }
                end
            end
        end
        if #pr == 0 then
            return '<div class="bottom-row"><span class="row-head">授权与计费状态</span>'
                .. '<div class="row-items"><span class="kv cache"><b>开放权重 · 无官方按 Token 计费 API</b></span></div></div>'
        end

        local cn = is_cn_model(e, mi)
        local sym, cur = cn and "¥" or "$", cn and "CNY" or "USD"
        local USD_RATE = 7.2
        local function conv(v) return v and (math.floor(v * USD_RATE * 100 + 0.5) / 100) or nil end

        local std, off, tiers = {}, {}, {}
        local function collect(p)
            if p.cur == cur then
                if p.tier == "off_peak" then off[#off + 1] = p
                elseif (p.min ~= nil and p.min ~= 0) or p.max ~= nil then tiers[#tiers + 1] = p
                else std[#std + 1] = p end
            end
        end
        for _, p in ipairs(pr) do collect(p) end
        if #std == 0 and #off == 0 and #tiers == 0 and cn then
            for _, p in ipairs(pr) do
                if p.cur == "USD" then
                    collect({ cur = "CNY", tier = p.tier, min = p.min, max = p.max,
                        input = conv(p.input), output = conv(p.output),
                        thinking = conv(p.thinking), cache = conv(p.cache) })
                end
            end
        end

        local rows = {}
        if #std > 0 then
            local s = std[1]
            local ii, oo = fmt_price(s.input), fmt_price(s.output)
            local kv = {}
            if ii then kv[#kv + 1] = '<span class="kv">输入 <b>' .. sym .. ii .. '</b></span>' end
            if oo then kv[#kv + 1] = '<span class="kv">输出 <b>' .. sym .. oo .. '</b></span>' end
            local th = fmt_price(s.thinking)
            if th and oo and th ~= oo then
                kv[#kv + 1] = '<span class="kv think">思考 <b>' .. sym .. th .. '</b></span>'
            end
            local cc = fmt_price(s.cache)
            if cc then kv[#kv + 1] = '<span class="kv cache">缓存命中 <b>' .. sym .. cc .. '</b></span>' end
            if #kv > 0 then
                rows[#rows + 1] = '<div class="bottom-row"><span class="row-head">标准单价 · ' .. cur .. '/1M Tokens</span>'
                    .. '<div class="row-items">' .. table.concat(kv) .. '</div></div>'
            end
        end
        if #off > 0 then
            local o = off[1]
            local ii, oo = fmt_price(o.input), fmt_price(o.output)
            local kv = {}
            local cc = fmt_price(o.cache)
            if cc then kv[#kv + 1] = '<span class="kv offpeak">缓存命中 <b>' .. sym .. cc .. '</b></span>' end
            if ii then kv[#kv + 1] = '<span class="kv offpeak">输入 <b>' .. sym .. ii .. '</b></span>' end
            if oo then kv[#kv + 1] = '<span class="kv offpeak">输出 <b>' .. sym .. oo .. '</b></span>' end
            if #kv > 0 then
                rows[#rows + 1] = '<div class="bottom-row"><span class="row-head offpeak">谷时段优惠 · 峰谷闲时</span>'
                    .. '<div class="row-items">' .. table.concat(kv) .. '</div></div>'
            end
        end
        if #tiers > 0 then
            local tkv, seen = {}, {}
            for _, t in ipairs(tiers) do
                local ii, oo = fmt_price(t.input), fmt_price(t.output)
                if ii and oo then
                    local rng = (t.max == nil or t.max == 0) and ('>' .. fmt_context(t.min)) or ('≤' .. fmt_context(t.max))
                    local rk = tostring(t.input or "") .. "/" .. tostring(t.output or "")
                    if not seen[rk] then
                        seen[rk] = true
                        tkv[#tkv + 1] = '<span class="kv">' .. rng .. ' <b>' .. sym .. ii .. '/' .. sym .. oo .. '</b></span>'
                    end
                end
            end
            if #tkv > 0 then
                rows[#rows + 1] = '<div class="bottom-row"><span class="row-head">上下文阶梯 · ' .. cur .. '/1M</span>'
                    .. '<div class="row-items">' .. table.concat(tkv) .. '</div></div>'
            end
        end
        return table.concat(rows)
    end

    local function spec_cell(lbl, val, cls)
        local vstr = tostring(val or "—")
        local c = "spec-val"
        if cls and cls ~= "" then c = c .. " " .. cls end
        if #vstr > 11 then c = c .. " compact" end
        return string.format('<div><div class="spec-lbl">%s</div><div class="%s">%s</div></div>',
            escape_html(lbl), c, escape_html(vstr))
    end

    function M.fill_model_template(tpl, e)
        local m = e.meta or {}
        local llm = e.llm or {}
        local mi = (e.sub == "models") and M.find(m.name or (e.owner .. "/" .. e.repo)) or nil
        local cat_tag, tag_cls = infer_category(e, mi)
        local accent_cls = (tag_cls == "violet") and "violet" or "accent"

        local chips, seen_c = {}, {}
        local function add_chip(c)
            if c and c ~= "" and not seen_c[c] then
                seen_c[c] = true
                chips[#chips + 1] = '<span class="mod-chip">' .. escape_html(c) .. '</span>'
            end
        end

        if e.sub == "datasets" then
            add_chip(m.format or "Parquet/JSON")
            if m.configs and #m.configs > 0 then add_chip("多配置 Splits") end
        elseif e.sub == "spaces" or e.sub == "studios" then
            if m.sdk and m.sdk ~= "" then add_chip(m.sdk) end
            add_chip("在线 Demo")
        else
            for _, mod in ipairs((mi and mi.md) or {}) do
                if MOD_LABELS[mod] then add_chip(MOD_LABELS[mod]) end
            end
            if #chips == 0 and m.library and m.library ~= "" then add_chip(m.library) end
            if #chips == 0 and m.pipeline and m.pipeline ~= "" then add_chip(m.pipeline) end
        end

        local spec_cells = {}
        local dl_like = fmt_count(m.downloads or 0) .. " / " .. fmt_count(m.likes or 0)
        local lic = (m.license and m.license ~= "") and m.license or "详见仓库"

        if e.sub == "datasets" then
            local fcnt = m.files_count and (tostring(m.files_count) .. " 文件") or ((m.size and tostring(m.size) ~= "") and tostring(m.size) or "Dataset")
            spec_cells = {
                spec_cell("数据规模/文件", fcnt, accent_cls),
                spec_cell("数据格式", m.format or "多格式", ""),
                spec_cell("数据协议", lic, ""),
                spec_cell("下载 / 点赞", dl_like, ""),
            }
        elseif e.sub == "spaces" or e.sub == "studios" then
            spec_cells = {
                spec_cell("开发框架 SDK", m.sdk or "Gradio/Docker", accent_cls),
                spec_cell("运行硬件", m.hardware or "Cloud GPU/CPU", ""),
                spec_cell("开源协议", lic, ""),
                spec_cell("点赞数", fmt_count(m.likes or 0), ""),
            }
        else
            local pval, pknown = model_params(e, mi)
            local ctx = model_ctx(e, mi)
            local col2_lbl, col2_val = "上下文窗口", ctx and fmt_context(ctx) or (m.pipeline or "Open Weights")
            spec_cells = {
                spec_cell("参数规模", pknown and pval or (m.library or "—"), accent_cls),
                spec_cell(col2_lbl, col2_val, ""),
                spec_cell("开源协议", lic, ""),
                spec_cell("下载 / 点赞", dl_like, ""),
            }
        end

        local bottom_rows = ""
        if e.sub == "datasets" then
            if type(m.configs) == "table" and #m.configs > 0 then
                local names = {}
                for _, c in ipairs(m.configs) do
                    if c.name and c.name ~= "" then names[#names + 1] = c.name end
                end
                if #names > 0 then
                    bottom_rows = '<div class="bottom-row"><span class="row-head">数据集切分 / Subsets</span>'
                        .. '<div class="row-items"><span class="kv"><b>' .. escape_html(table.concat(names, " / ")) .. '</b></span></div></div>'
                end
            end
        elseif e.sub == "models" then
            bottom_rows = build_pricing_rows(e, mi)
        end

        local desc = (llm.desc_cn and llm.desc_cn ~= "" and llm.desc_cn)
            or (llm.title and llm.title ~= "" and llm.title)
            or (llm.summary and llm.summary ~= "" and llm.summary)
            or (m.desc or "")

        local data = {
            TAG_CLS = tag_cls,
            CATEGORY_TAG = escape_html(cat_tag),
            MOD_CHIPS = table.concat(chips),
            PLATFORM_BADGE = platform_badge_html(e),
            OWNER = escape_html(e.owner),
            REPO = escape_html(e.repo),
            DESC = escape_html(desc),
            AVATAR_BLOCK = avatar_block_html(e, m),
            SPECS_HTML = table.concat(spec_cells),
            BOTTOM_SECTION = (bottom_rows ~= "" and ('<div class="bottom-rows">' .. bottom_rows .. '</div>') or ""),
        }
        local out = tpl
        for k, v in pairs(data) do
            out = out:gsub("{{" .. k .. "}}", function() return tostring(v) end)
        end
        return out
    end

    M.escape_html = escape_html
    M.fmt_count = fmt_count
    M.fmt_context = fmt_context
    M.fmt_params_count = fmt_params_count
    M.params_from_name = params_from_name
    M.model_params = model_params
    M.model_ctx = model_ctx
    M.platform_badge_html = platform_badge_html
    M.avatar_block_html = avatar_block_html
    M.spec_cell = spec_cell
    M.build_pricing_rows = build_pricing_rows

    return M
end
