-- ====================================================================
-- model-summary AI 模型 / 数据集 / Space 总结插件
-- --------------------------------------------------------------------
-- 识别 Hugging Face（含 hf-mirror.com）与 ModelScope（魔搭）链接，
-- 拉取模型/数据集元信息、组织/个人用户头像、modeldb 定价/规格数据与 README，
-- 总结后渲染动态高度 C-1 卡片并持久化至共享历史表供日报复用。
-- ====================================================================

local jn = require("jn")

---@diagnostic disable: undefined-global

do
    local ok, err = pcall(function()
        local old_path = package and package.path or ""
        if package then package.path = "data/pluggins/model-summary/?.lua;" .. tostring(old_path or "") end
    end)
    if not ok and jn.log and jn.log.warn then
        jn.log.warn("[model-summary] 设置 package.path 失败: " .. tostring(err))
    end
end

local common = require("common")(jn)
local modeldb = require("modeldb")(jn)
local collection = require("collection")(jn, common, modeldb)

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
        jn.log.warn("[model-summary] 初始化历史持久化表失败: " .. tostring(err))
    end
end

local function persist_history(gid, entry, text, images)
    if type(jn.database) ~= "table" or type(jn.database.exec) ~= "function" then return end
    if not entry or trim(text) == "" then return end
    local owner = tostring(entry.owner or "")
    local repo = tostring(entry.repo or "")
    local rkey = ((owner ~= "" and repo ~= "") and (owner .. "/" .. repo) or tostring(entry.key or "")):lower()
    local kind = tostring(entry.kind or "hf")
    local url = tostring(entry.url or "")
    local name = tostring((entry.meta and entry.meta.name) or (owner .. "/" .. repo))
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
        jn.log.warn("[model-summary] 写入历史持久化失败: " .. tostring(err))
    end
end

init_db()

-- --------------------------------------------------------------------
-- URL 解析：Hugging Face / hf-mirror & ModelScope
-- --------------------------------------------------------------------
local HF_RESERVED = {
    datasets = true, spaces = true, models = true, docs = true, blog = true,
    pricing = true, login = true, join = true, settings = true, organizations = true,
    tasks = true, learn = true, inference = true, endpoints = true, papers = true,
    collections = true,
}

local function split_slash(s)
    local parts = {}
    for p in tostring(s or ""):gmatch("[^/]+") do parts[#parts + 1] = p end
    return parts
end

local function parse_urls(raw)
    if not raw or raw == "" then return {} end
    local enable_hf = cfg_bool("enable_huggingface", true)
    local enable_ms = cfg_bool("enable_modelscope", true)
    local enable_col = cfg_bool("enable_collections", true)
    local seen, entries = {}, {}

    for full_url in raw:gmatch("https?://[^%s\"'<>%]%)]+") do
        local clean = full_url:gsub("[,%.;:!?]+$", "")
        local _, host, tail = clean:match("^(https?)://([^/]+)(.*)$")
        if host and tail and tail ~= "" and tail ~= "/" then
            local hlow = host:lower():gsub("^www%.", "")
            local path_no_q = (tail:match("^([^?#]*)") or ""):gsub("/+$", "")
            local parts = split_slash(path_no_q)

            if enable_hf and (hlow == "huggingface.co" or hlow == "hf-mirror.com") then
                local sub, owner, repo = "models", nil, nil
                if enable_col and #parts >= 3 and parts[1] == "collections" then
                    sub, owner, repo = "collections", parts[2], parts[3]
                elseif #parts >= 3 and (parts[1] == "datasets" or parts[1] == "spaces") then
                    sub, owner, repo = parts[1], parts[2], parts[3]
                elseif #parts >= 2 and not HF_RESERVED[parts[1]:lower()] then
                    sub, owner, repo = "models", parts[1], parts[2]
                end
                if owner and repo and owner ~= "" and repo ~= "" then
                    local key = "hf:" .. sub .. ":" .. owner .. "/" .. repo
                    if not seen[key] then
                        seen[key] = true
                        local url_seg = (sub == "models") and (owner .. "/" .. repo) or (sub .. "/" .. owner .. "/" .. repo)
                        entries[#entries + 1] = {
                            kind = "hf", sub = sub, owner = owner, repo = repo, key = key,
                            url = "https://huggingface.co/" .. url_seg,
                        }
                    end
                end
            elseif enable_ms and (hlow == "modelscope.cn" or hlow == "modelscope.ai") then
                local kind = (hlow == "modelscope.ai") and "ms_ai" or "ms"
                local base_url = "https://" .. common.ms_host(kind)
                local sub, owner, repo = nil, nil, nil
                if enable_col and #parts >= 3 and parts[1] == "collections" then
                    sub, owner, repo = "collections", parts[2], parts[3]
                elseif #parts >= 3 and (parts[1] == "models" or parts[1] == "datasets" or parts[1] == "studios") then
                    sub, owner, repo = parts[1], parts[2], parts[3]
                end
                if sub and owner and repo and owner ~= "" and repo ~= "" then
                    local key = kind .. ":" .. sub .. ":" .. owner .. "/" .. repo
                    if not seen[key] then
                        seen[key] = true
                        entries[#entries + 1] = {
                            kind = kind, sub = sub, owner = owner, repo = repo, key = key,
                            url = base_url .. "/" .. sub .. "/" .. owner .. "/" .. repo,
                        }
                    end
                end
            end
        end
    end
    return entries
end

-- --------------------------------------------------------------------
-- 缓存读写
-- --------------------------------------------------------------------
local function model_cache_key(e)
    return "model_intro:v3:" .. e.key
end

local function model_cache_get(e)
    local v = jn.cache.get(model_cache_key(e))
    if type(v) ~= "table" then return nil end
    if cfg_bool("card_enabled", true) and (v.card_url == nil or v.card_url == "") then return nil end
    if (v.title == nil or v.title == "") and (v.summary == nil or v.summary == "") then return nil end
    return v
end

local function model_cache_set(e, content)
    if type(content) ~= "table" then return end
    if (content.title == nil or content.title == "") and (content.summary == nil or content.summary == "") then return end
    jn.cache.set(model_cache_key(e), content, cfg_num("cache_ttl", 604800))
end

-- --------------------------------------------------------------------
-- HTTP 头与 API 解析
-- --------------------------------------------------------------------
local function hf_host()
    return cfg_bool("hf_mirror", true) and "hf-mirror.com" or "huggingface.co"
end

local function hf_proxy()
    if cfg_bool("hf_mirror", true) then return nil end
    local p = cfg_string("proxy", "")
    return (p ~= "") and p or nil
end

local function hf_headers()
    local h = { ["User-Agent"] = "JuanNiang-Neo-model-summary/1.0" }
    local tok = cfg_string("hf_token", "")
    if tok ~= "" then h["Authorization"] = "Bearer " .. tok end
    return h
end

local function ms_headers()
    local h = { ["User-Agent"] = "JuanNiang-Neo-model-summary/1.0" }
    local tok = cfg_string("ms_token", "")
    if tok ~= "" then h["Authorization"] = "Bearer " .. tok end
    return h
end

local function platform_host(kind)
    if kind == "hf" then return hf_host() end
    return common.ms_host(kind)
end

local function platform_proxy(kind)
    if kind == "hf" then return hf_proxy() end
    if kind == "ms_ai" and cfg_bool("ms_ai_proxy", false) then
        local p = cfg_string("proxy", "")
        return (p ~= "") and p or nil
    end
    return nil
end

local function platform_headers(kind)
    if kind == "hf" then return hf_headers() end
    return ms_headers()
end

local function should_embed_avatar(kind)
    return kind == "hf" or (kind == "ms_ai" and cfg_bool("ms_ai_proxy", false))
end

local function avatar_fetch_proxy(kind)
    if kind == "hf" then
        local p = cfg_string("proxy", "")
        return (p ~= "") and p or nil
    end
    return platform_proxy(kind)
end

local function normalize_hf_avatar(url)
    local u = trim(url)
    if u == "" then return "" end
    if u:sub(1, 1) == "/" then return "https://" .. hf_host() .. u end
    return u
end

local function guess_img_mime(bytes, url)
    if bytes:sub(1, 4) == "\137PNG" then return "image/png" end
    if bytes:sub(1, 4) == "GIF8" then return "image/gif" end
    if bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then return "image/webp" end
    if bytes:sub(1, 32):lower():find("<svg", 1, true) then return "image/svg+xml" end
    local u = tostring(url or ""):lower()
    if u:find("%.png") then return "image/png" end
    if u:find("%.webp") then return "image/webp" end
    if u:find("%.svg") then return "image/svg+xml" end
    return "image/jpeg"
end

local function avatar_data_uri(bytes, url)
    if type(bytes) ~= "string" or #bytes == 0 or #bytes > 262144 then return nil end
    local b64 = common.b64_encode(bytes)
    if not b64 or b64 == "" then return nil end
    return "data:" .. guess_img_mime(bytes, url) .. ";base64," .. b64
end

local function extract_config_ctx(d)
    if type(d) ~= "table" then return nil end
    local candidates = {
        d.max_position_embeddings,
        type(d.text_config) == "table" and d.text_config.max_position_embeddings or nil,
        type(d.llm_config) == "table" and d.llm_config.max_position_embeddings or nil,
        type(d.language_config) == "table" and d.language_config.max_position_embeddings or nil,
        d.seq_length,
        d.max_seq_len,
        d.n_positions,
    }
    for i = 1, 7 do
        local n = tonumber(candidates[i])
        if n and n >= 128 then return n end
    end
    return nil
end

local function extract_hf_meta(e, d)
    local st = d.safetensors
    local param_count = nil
    if type(st) == "table" then
        if type(st.parameters) == "table" then
            local sum = 0
            for _, v in pairs(st.parameters) do sum = sum + (tonumber(v) or 0) end
            if sum > 0 then param_count = sum end
        end
        if not param_count then param_count = tonumber(st.total) end
    end
    local cd = type(d.cardData) == "table" and d.cardData or {}
    local lic = cd.license
    if type(lic) == "table" then lic = lic[1] end
    if (not lic or lic == "") and type(d.tags) == "table" then
        for _, tg in ipairs(d.tags) do
            local l = tostring(tg):match("^license:(.+)$")
            if l then lic = l break end
        end
    end
    local ds_configs, fmt = nil, nil
    if e.sub == "datasets" then
        if type(cd.configs) == "table" then
            ds_configs = {}
            for i, c in ipairs(cd.configs) do
                if i > 6 then break end
                ds_configs[#ds_configs + 1] = { name = tostring(c.config_name or "") }
            end
        end
        if type(d.tags) == "table" then
            for _, tg in ipairs(d.tags) do
                local f = tostring(tg):match("^format:(.+)$")
                if f then fmt = f break end
            end
        end
    end
    return {
        name = d.id or (e.owner .. "/" .. e.repo),
        pipeline = d.pipeline_tag,
        library = d.library_name,
        license = lic and tostring(lic) or "",
        downloads = d.downloads or 0,
        likes = d.likes or 0,
        files_count = type(d.siblings) == "table" and #d.siblings or nil,
        configs = ds_configs,
        format = fmt,
        sdk = d.sdk,
        hardware = type(d.runtime) == "table" and type(d.runtime.hardware) == "table" and d.runtime.hardware.current or nil,
        params = param_count,
        avatar = nil,
    }
end

local function extract_ms_meta(e, d)
    local org_av = type(d.Organization) == "table" and d.Organization.Avatar or nil
    local av = (org_av and org_av ~= "" and org_av) or (d.Avatar and d.Avatar ~= "" and d.Avatar) or nil
    return {
        name = e.owner .. "/" .. e.repo,
        desc = d.Description,
        chinese_name = d.ChineseName,
        downloads = d.Downloads or 0,
        likes = d.Likes or 0,
        size = d.Size,
        license = d.License or "",
        readme_content = d.ReadmeContent,
        sdk = d.SdkType or d.Sdk,
        avatar = av,
    }
end

-- --------------------------------------------------------------------
-- LLM 总结提示词与卡片渲染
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
    local max_c = tostring(cfg_num("summary_max_chars", 400))
    local p = [[你是中文 AI 模型与开源数据集总结助手。请对输入的每个 Hugging Face / ModelScope（魔搭）仓库（模型 / 数据集 / Space 交互应用）进行精准总结。
铁律：仅基于官方元数据与 README 真实给出的参数/能力/架构总结，禁止编造 benchmark 数字、参数量或定价，禁止输出“未提及/未给出”等套话。
输出字段规范：
- type: 精准短标签，如 "对话推理 · MoE"、"语音合成 · TTS"、"语音识别 · ASR"、"3D 内容生成"、"文生图 · DiT"、"Dataset · 预训练语料"、"Space · 在线应用"。
- title: 一句话中文定位（≤50字）。
- desc_cn: 适合卡片展示的简洁中文简介（1~2句，≤110字）。
- summary: 全面介绍核心技术特性、架构参数/模态、训练数据/数据集格式与典型用法（__MIN__~__MAX__字）。

严格只输出 JSON（不要 markdown 代码块）：
{"models":[{"index":1,"type":"类型标签","title":"一句话中文定位","desc_cn":"卡片简洁中文简介","summary":"核心内容总结"}]}]]
    return p:gsub("__MIN__", min_c):gsub("__MAX__", max_c)
end

local function model_input_for_llm(e, idx)
    local parts = { string.format("【资源 %d · 平台=%s · 类别=%s】", idx, common.platform_label(e.kind), tostring(e.sub)) }
    local m = e.meta or {}
    parts[#parts + 1] = "名称：" .. (m.name or (e.owner .. "/" .. e.repo))
    parts[#parts + 1] = "链接：" .. e.url
    if m.pipeline and m.pipeline ~= "" then parts[#parts + 1] = "Pipeline：" .. m.pipeline end
    if m.library and m.library ~= "" then parts[#parts + 1] = "Library：" .. m.library end
    if m.license and m.license ~= "" then parts[#parts + 1] = "开源协议：" .. m.license end
    if m.chinese_name and m.chinese_name ~= "" then parts[#parts + 1] = "中文名：" .. m.chinese_name end
    if m.desc and m.desc ~= "" then parts[#parts + 1] = "简介：" .. m.desc end
    if e.readme and e.readme ~= "" then parts[#parts + 1] = "README：\n" .. e.readme end
    return table.concat(parts, "\n")
end

local function compose_section(e)
    if e.sub == "collections" then
        return collection.compose_text(e)
    end
    local lines = {}
    local m = e.meta or {}
    local name = m.name or (e.owner .. "/" .. e.repo)
    local has_llm = common.has_valid_llm(e)
    local wm = has_llm and common.WATERMARK or ""
    lines[#lines + 1] = "📦 " .. name .. wm

    local llm = e.llm
    local desc_line = (llm and llm.title ~= "" and llm.title) or (llm and llm.desc_cn ~= "" and llm.desc_cn)
        or (m.chinese_name and m.chinese_name ~= "" and m.chinese_name)
    if e.sub == "datasets" and desc_line and not desc_line:find("数据集", 1, true) then
        desc_line = desc_line .. " 数据集"
    end
    if desc_line and desc_line ~= "" then
        lines[#lines + 1] = "📝 " .. desc_line
    end
    local summary = (llm and llm.summary) or (m.desc or "")
    if summary ~= "" then
        lines[#lines + 1] = summary
    end
    lines[#lines + 1] = e.url
    return table.concat(lines, "\n")
end

local function send_batch(batch)
    for _, e in ipairs(batch.entries) do
        if e.owned_dedup then jn.cache.del("dedup:" .. e.key) end
    end
    local segs, persisted, first = {}, {}, true
    local send_card = cfg_bool("card_enabled", true)
    for _, e in ipairs(batch.entries) do
        if not e.skipped and (e.llm or not e.err) then
            local view = e._group_view or e
            local txt = compose_section(view)
            if not first then txt = "\n\n" .. txt end
            first = false
            segs[#segs + 1] = { type = "text", data = { text = txt } }
            local imgs = {}
            if send_card and e.card_url and e.card_url ~= "" then
                segs[#segs + 1] = { type = "image", data = { file = e.card_url } }
                imgs[#imgs + 1] = e.card_url
            end
            if common.has_valid_llm(view) then
                persisted[#persisted + 1] = { entry = view, text = compose_section(view), images = imgs }
            end
        end
    end
    if #segs == 0 then return end
    local t = batch.target
    if t.reply_quote and t.message_id ~= nil and tostring(t.message_id) ~= "" then
        table.insert(segs, 1, { type = "reply", data = { id = tostring(t.message_id) } })
    end
    local text_segs, has_img = {}, false
    for _, seg in ipairs(segs) do
        if type(seg) == "table" and seg.type == "image" then
            has_img = true
        else
            text_segs[#text_segs + 1] = seg
        end
    end
    local sent_done = false
    if has_img then
        local sync_fn = (t.message_type == "group") and jn.onebot11.send_group_msg_sync
            or jn.onebot11.send_private_msg_sync
        if sync_fn then
            local ok, serr = sync_fn(t.target_id, segs)
            if ok then
                sent_done = true
            else
                local s = tostring(serr or ""):lower()
                if s:find("timeout", 1, true) or s:find("deadline exceeded", 1, true) then
                    jn.log.warn("[model-summary] 图文发送响应超时，跳过纯文本降级防双发: " .. tostring(serr))
                    sent_done = true
                else
                    jn.log.warn("[model-summary] 封面/卡片发送失败，直接发送纯文本总结（不补发图片）: " .. tostring(serr))
                    segs = text_segs
                end
            end
        end
    end
    if not sent_done then
        if t.message_type == "group" then
            jn.onebot11.send_group_msg(t.target_id, segs)
        else
            jn.onebot11.send_private_msg(t.target_id, segs)
        end
    end
    local gid = (t.message_type == "group") and (tonumber(t.target_id) or 0) or 0
    for _, item in ipairs(persisted) do
        pcall(persist_history, gid, item.entry, item.text, item.images)
    end
end

-- --------------------------------------------------------------------
-- T2I 卡片渲染（全页动态高度）
-- --------------------------------------------------------------------
local card_ctx = {}

local function slim_collection_for_cache(col)
    if type(col) ~= "table" then return nil end
    local function slim_list(arr)
        local out = {}
        for _, it in ipairs(arr or {}) do
            out[#out + 1] = { repo = it.repo, id = it.id }
        end
        return out
    end
    local fams = {}
    for _, f in ipairs(col.families or {}) do
        local rr = f.rep_ref
        local slim_rr = nil
        if rr then
            local rm = type(rr.meta) == "table" and rr.meta or {}
            slim_rr = {
                owner = rr.owner,
                repo = rr.repo,
                id = rr.id,
                pipeline = rr.pipeline,
                downloads = rr.downloads,
                likes = rr.likes,
                ctx = rr.ctx,
                meta = {
                    name = rm.name,
                    pipeline = rm.pipeline,
                    license = rm.license,
                    downloads = rm.downloads,
                    likes = rm.likes,
                    size = rm.size,
                    params = rm.params,
                    ctx = rm.ctx or rr.ctx,
                },
            }
        end
        fams[#fams + 1] = {
            key = f.key,
            name = f.name,
            items = slim_list(f.items),
            quant_tags = f.quant_tags or {},
            stage_tags = f.stage_tags or {},
            downloads = f.downloads or 0,
            likes = f.likes or 0,
            rep_ref = slim_rr,
        }
    end
    return {
        title = col.title,
        desc = col.desc,
        owner_name = col.owner_name,
        avatar_url = col.avatar_url,
        total_count = col.total_count,
        total_downloads = col.total_downloads or 0,
        total_likes = col.total_likes or 0,
        models = slim_list(col.models),
        datasets = slim_list(col.datasets),
        spaces = slim_list(col.spaces),
        families = fams,
    }
end

local function finish_cards(batch)
    for idx, ct in pairs(batch.pending_content or {}) do
        local e = batch.llm_usable and batch.llm_usable[idx]
        if e and common.has_valid_llm(e) then
            ct.card_url = e.card_url or ""
            if e.sub == "collections" and e.collection then
                ct.collection = slim_collection_for_cache(e.collection)
            end
            if not e._group_sanitized then
                model_cache_set(e, ct)
            end
        end
    end
    send_batch(batch)
end

local function start_cards(batch)
    local usable = batch.llm_usable or {}
    local is_group = batch.target and batch.target.message_type == "group"
    if is_group then
        for _, e in ipairs(usable) do
            local view, changed = common.sanitize_entry_for_group(e)
            if changed then
                e._group_view = view
                e._group_sanitized = true
                e.card_url = ""
            end
        end
    end
    local tpl = jn.file.read("templates/model.html")
    local enabled = cfg_bool("card_enabled", true)
        and tpl ~= nil and jn.t2i ~= nil and jn.t2i.is_active() and jn.t2i.generate_url_async ~= nil
    if not enabled then
        finish_cards(batch)
        return
    end
    local pending = 0
    for idx, e in ipairs(usable) do
        if e._group_sanitized or not e.card_url or e.card_url == "" then
            local view = e._group_view or e
            local html = (e.sub == "collections")
                and collection.fill_collection_template(tpl, view)
                or modeldb.fill_model_template(tpl, view)
            pending = pending + 1
            local rid = jn.t2i.generate_url_async(html, {
                viewport_width = cfg_num("card_width", 900),
                viewport_height = cfg_num("card_height", 450),
                full_page = true,
            }, { idx = idx })
            if not rid or rid == 0 then
                pending = pending - 1
                e.card_url = nil
            else
                card_ctx[rid] = batch
            end
        end
    end
    batch.card_pending = pending
    if pending == 0 then
        finish_cards(batch)
    end
end

function on_t2i_response(req_id, ctx, result, err)
    local batch = card_ctx[req_id]
    card_ctx[req_id] = nil
    if not batch then return end
    local idx = ctx and ctx.idx
    local e = batch.llm_usable and idx and batch.llm_usable[idx]
    if err or not result or result == "" then
        jn.log.warn("[model-summary] 卡片渲染失败 idx=" .. tostring(idx) .. " err=" .. tostring(err))
        if e then e.card_url = nil end
    else
        if e then e.card_url = result end
    end
    batch.card_pending = (batch.card_pending or 1) - 1
    if batch.card_pending <= 0 then
        finish_cards(batch)
    end
end

-- --------------------------------------------------------------------
-- 串行 LLM 队列 + HTTP 回调
-- --------------------------------------------------------------------
local llm_ctx, LLM_QUEUE, llm_busy, llm_last_at = {}, {}, false, 0

local function pump_llm_queue()
    if llm_busy or #LLM_QUEUE == 0 then return end
    local min_gap = math.max(0, cfg_num("llm_min_interval", 3))
    local elapsed = os.time() - llm_last_at
    if llm_last_at > 0 and elapsed < min_gap and jn.timer and jn.timer.after then
        llm_busy = true
        jn.timer.after(min_gap - elapsed, { action = "llm_pump" })
        return
    end
    local job = table.remove(LLM_QUEUE, 1)
    if not job then return end
    local rid = jn.llm.chat_async(job.messages, { timeout = cfg_num("llm_timeout", 60) })
    if not rid or rid == 0 then
        job.batch.llm_pending = (job.batch.llm_pending or 1) - 1
        if job.batch.llm_pending <= 0 then start_cards(job.batch) end
        pump_llm_queue()
        return
    end
    llm_busy = true
    llm_last_at = os.time()
    llm_ctx[rid] = job
end

local function complete_llm_job(job)
    llm_busy = false
    local batch = job and job.batch
    if batch then
        batch.llm_pending = (batch.llm_pending or 1) - 1
        if batch.llm_pending <= 0 then
            start_cards(batch)
        end
    end
    pump_llm_queue()
end

local function parse_variants_map(raw)
    local out = {}
    if type(raw) ~= "table" then return out end
    if #raw > 0 then
        for _, v in ipairs(raw) do
            if type(v) == "table" and v.name and v.role then
                out[tostring(v.name):lower()] = tostring(v.role)
            end
        end
    else
        for k, v in pairs(raw) do
            if type(v) == "string" and v ~= "" then
                out[tostring(k):lower()] = v
            end
        end
    end
    return out
end

local function start_llm(batch)
    if batch.llm_started then return end
    batch.llm_started = true
    local usable = {}
    for _, i in ipairs(batch.uncached) do
        local e = batch.entries[i]
        if not e.err and e.meta then usable[#usable + 1] = e end
    end
    if #usable == 0 then
        send_batch(batch)
        return
    end
    batch.llm_usable = usable
    batch.pending_content = {}
    if not cfg_bool("enable_summary", true) or not jn.llm or not jn.llm.available() then
        start_cards(batch)
        return
    end

    local ctx_note = batch.context_text and batch.context_text ~= ""
        and ("\n\n用户发送时附带补充说明：\n" .. batch.context_text) or ""
    local jobs, single_indices, single_parts = {}, {}, {}

    for idx, e in ipairs(usable) do
        if e.sub == "collections" then
            local prompt_txt = collection.collection_input_for_llm(e, idx, cfg_num("model_readme_max_chars", 30000))
            local msgs = {
                { role = "system", content = collection.llm_system_prompt(cfg_num("summary_min_chars", 50), cfg_num("summary_max_chars", 400)) },
                { role = "user", content = prompt_txt .. ctx_note },
            }
            jobs[#jobs + 1] = { batch = batch, is_collection = true, idx = idx, messages = msgs }
        else
            single_indices[#single_indices + 1] = idx
            single_parts[#single_parts + 1] = model_input_for_llm(e, #single_indices)
        end
    end

    if #single_indices > 0 then
        local msgs = {
            { role = "system", content = llm_system_prompt() },
            { role = "user", content = table.concat(single_parts, "\n\n") .. ctx_note },
        }
        jobs[#jobs + 1] = { batch = batch, is_collection = false, indices = single_indices, messages = msgs }
    end

    batch.llm_pending = #jobs
    for _, job in ipairs(jobs) do
        LLM_QUEUE[#LLM_QUEUE + 1] = job
    end
    pump_llm_queue()
end

local function enqueue_http(batch, url, ctx_tbl, hdrs, proxy)
    local rid = jn.http.get_async(url, ctx_tbl, hdrs, proxy)
    if rid and rid ~= 0 then
        batch.pending = batch.pending + 1
        return true
    end
    return false
end

local function enqueue_avatar_img(batch, idx, kind, img_url)
    if not img_url or img_url == "" then return false end
    return enqueue_http(batch, img_url,
        { batch = batch, idx = idx, stage = "avatar_img", url = img_url },
        platform_headers(kind), avatar_fetch_proxy(kind))
end

local function start_collection_reps(batch, idx, e)
    local col = collection.cluster_collection(e.collection, cfg_num("max_collection_reps", 5))
    e.meta = {
        name = (col.title and col.title ~= "") and col.title or (e.owner .. "/" .. e.repo),
        desc = col.desc,
        downloads = col.total_downloads or 0,
        likes = col.total_likes or 0,
        avatar = col.avatar_url,
    }
    if e.meta.avatar and e.meta.avatar ~= "" and should_embed_avatar(e.kind) then
        enqueue_avatar_img(batch, idx, e.kind, e.meta.avatar)
    end
    local host = platform_host(e.kind)
    local proxy = platform_proxy(e.kind)
    local hdrs = platform_headers(e.kind)
    for r_idx, rep in ipairs(col.reps or {}) do
        if e.kind == "hf" then
            enqueue_http(batch, "https://" .. host .. "/api/models/" .. rep.id,
                { batch = batch, idx = idx, stage = "rep_meta", rep_idx = r_idx }, hdrs, proxy)
            enqueue_http(batch, "https://" .. host .. "/" .. rep.id .. "/raw/main/README.md",
                { batch = batch, idx = idx, stage = "rep_readme", rep_idx = r_idx }, hdrs, proxy)
            enqueue_http(batch, "https://" .. host .. "/" .. rep.id .. "/raw/main/config.json",
                { batch = batch, idx = idx, stage = "rep_config", rep_idx = r_idx }, hdrs, proxy)
        elseif common.is_ms_kind(e.kind) then
            local slug = rep.owner .. "/" .. rep.repo
            enqueue_http(batch, "https://" .. host .. "/api/v1/models/" .. slug,
                { batch = batch, idx = idx, stage = "rep_meta", rep_idx = r_idx }, hdrs, proxy)
            enqueue_http(batch, "https://" .. host .. "/models/" .. slug .. "/resolve/master/config.json",
                { batch = batch, idx = idx, stage = "rep_config", rep_idx = r_idx }, hdrs, proxy)
        end
    end
end

local function check_batch(batch)
    if batch.pending <= 0 then start_llm(batch) end
end

function on_http_response(req_id, ctx, result, err)
    if type(ctx) ~= "table" or not ctx.batch or not ctx.stage then return end
    local batch = ctx.batch
    local e = batch.entries[ctx.idx]
    local status = result and result.status or 0
    local body = result and result.body or ""
    local stage = ctx.stage

    if stage == "meta" then
        if err or status < 200 or status >= 300 then
            e.err = err or ("HTTP " .. tostring(status))
            jn.log.warn("[model-summary] 元数据获取失败 url=" .. (e.url or "") .. " err=" .. tostring(e.err))
        else
            local d = jn.json.decode(body)
            if type(d) ~= "table" then
                e.err = "响应格式异常"
            elseif common.is_ms_kind(e.kind) and d.Success == false then
                e.err = d.Message or "ModelScope 接口错误"
            elseif e.kind == "hf" then
                e.meta = extract_hf_meta(e, d)
            elseif common.is_ms_kind(e.kind) then
                e.meta = extract_ms_meta(e, d.Data or d)
                if e.meta.avatar and e.meta.avatar ~= "" and should_embed_avatar(e.kind) then
                    enqueue_avatar_img(batch, ctx.idx, e.kind, e.meta.avatar)
                end
                if e.meta.readme_content and e.meta.readme_content ~= "" then
                    e.readme = truncate(e.meta.readme_content, cfg_num("model_readme_max_chars", 30000))
                elseif e.sub == "models" then
                    local host = platform_host(e.kind)
                    local rm_url = "https://" .. host .. "/models/" .. e.owner .. "/" .. e.repo .. "/resolve/master/README.md"
                    enqueue_http(batch, rm_url, { batch = batch, idx = ctx.idx, stage = "readme" }, platform_headers(e.kind), platform_proxy(e.kind))
                end
            end
        end
    elseif stage == "readme" then
        if not err and status >= 200 and status < 300 and body ~= "" then
            e.readme = truncate(body, cfg_num("model_readme_max_chars", 30000))
        end
    elseif stage == "config" then
        if not err and status >= 200 and status < 300 and body ~= "" then
            local c = extract_config_ctx(jn.json.decode(body))
            if c then
                if e.meta then e.meta.ctx = c else e.pending_ctx = c end
            end
        end
    elseif stage == "col_meta" then
        if err or status < 200 or status >= 300 then
            e.err = err or ("HTTP " .. tostring(status))
            jn.log.warn("[model-summary] HF 合集获取失败 url=" .. (e.url or "") .. " err=" .. tostring(e.err))
        else
            local col = collection.parse_hf_collection(jn.json.decode(body), e.owner)
            if not col then
                e.err = "HF 合集响应格式异常"
            else
                if col.avatar_url and col.avatar_url ~= "" then
                    col.avatar_url = normalize_hf_avatar(col.avatar_url)
                end
                e.collection = col
                start_collection_reps(batch, ctx.idx, e)
            end
        end
    elseif stage == "col_page" then
        if err or status < 200 or status >= 300 then
            e.err = err or ("HTTP " .. tostring(status))
            jn.log.warn("[model-summary] MS 合集页面获取失败 url=" .. (e.url or "") .. " err=" .. tostring(e.err))
        else
            local col = collection.parse_ms_detail_html(body)
            if not col or not col.fid or col.fid == "" then
                e.err = "合集详情解析失败"
            else
                e.collection = col
                local host = platform_host(e.kind)
                local items_url = "https://" .. host .. "/api/v1/collections?Fid=" .. tostring(col.fid) .. "&PageNumber=1&PageSize=50"
                enqueue_http(batch, items_url, { batch = batch, idx = ctx.idx, stage = "col_items" }, platform_headers(e.kind), platform_proxy(e.kind))
            end
        end
    elseif stage == "col_items" then
        if err or status < 200 or status >= 300 then
            e.err = err or ("HTTP " .. tostring(status))
            jn.log.warn("[model-summary] MS 合集条目获取失败 url=" .. (e.url or "") .. " err=" .. tostring(e.err))
        else
            local d = jn.json.decode(body)
            if type(d) ~= "table" or d.Success == false then
                e.err = (type(d) == "table" and d.Message) or "合集条目响应异常"
            else
                local items = collection.parse_ms_elements(d.Data or d, e.owner)
                if #items == 0 then
                    e.err = "合集为空或无权访问"
                else
                    e.collection.items = items
                    start_collection_reps(batch, ctx.idx, e)
                end
            end
        end
    elseif stage == "rep_meta" then
        local rep = e.collection and e.collection.reps and ctx.rep_idx and e.collection.reps[ctx.rep_idx]
        if rep and not err and status >= 200 and status < 300 then
            local d = jn.json.decode(body)
            if type(d) == "table" then
                if e.kind == "hf" then
                    rep.meta = extract_hf_meta({ owner = rep.owner, repo = rep.repo, sub = "models" }, d)
                elseif common.is_ms_kind(e.kind) and d.Success ~= false then
                    rep.meta = extract_ms_meta({ owner = rep.owner, repo = rep.repo, sub = "models" }, d.Data or d)
                    if rep.meta.readme_content and rep.meta.readme_content ~= "" then
                        rep.readme = truncate(rep.meta.readme_content, cfg_num("model_readme_max_chars", 30000))
                    else
                        local host = platform_host(e.kind)
                        local rm_url = "https://" .. host .. "/models/" .. rep.owner .. "/" .. rep.repo .. "/resolve/master/README.md"
                        enqueue_http(batch, rm_url, { batch = batch, idx = ctx.idx, stage = "rep_readme", rep_idx = ctx.rep_idx }, platform_headers(e.kind), platform_proxy(e.kind))
                    end
                end
                if rep.meta and rep.pending_ctx and not rep.meta.ctx then
                    rep.meta.ctx = rep.pending_ctx
                end
            end
        end
    elseif stage == "rep_readme" then
        local rep = e.collection and e.collection.reps and ctx.rep_idx and e.collection.reps[ctx.rep_idx]
        if rep and not err and status >= 200 and status < 300 and body ~= "" then
            rep.readme = truncate(body, cfg_num("model_readme_max_chars", 30000))
        end
    elseif stage == "rep_config" then
        local rep = e.collection and e.collection.reps and ctx.rep_idx and e.collection.reps[ctx.rep_idx]
        if rep and not err and status >= 200 and status < 300 and body ~= "" then
            local c = extract_config_ctx(jn.json.decode(body))
            if c then
                rep.ctx = c
                if rep.meta then rep.meta.ctx = c else rep.pending_ctx = c end
            end
        end
    elseif stage == "avatar_org" then
        local got = ""
        if not err and status >= 200 and status < 300 and body ~= "" then
            local d = jn.json.decode(body)
            if type(d) == "table" and type(d.avatarUrl) == "string" and d.avatarUrl ~= "" then
                got = normalize_hf_avatar(d.avatarUrl)
            end
        end
        if got ~= "" then
            enqueue_avatar_img(batch, ctx.idx, "hf", got)
        else
            local u_url = "https://" .. hf_host() .. "/api/users/" .. e.owner .. "/overview"
            enqueue_http(batch, u_url, { batch = batch, idx = ctx.idx, stage = "avatar_user" }, hf_headers(), hf_proxy())
        end
    elseif stage == "avatar_user" then
        if not err and status >= 200 and status < 300 and body ~= "" then
            local d = jn.json.decode(body)
            if type(d) == "table" and type(d.avatarUrl) == "string" and d.avatarUrl ~= "" then
                enqueue_avatar_img(batch, ctx.idx, "hf", normalize_hf_avatar(d.avatarUrl))
            end
        end
    elseif stage == "avatar_img" then
        if not err and status >= 200 and status < 300 and body ~= "" then
            local uri = avatar_data_uri(body, ctx.url)
            if uri then
                if e.meta then e.meta.avatar_src = uri else e.pending_avatar = uri end
            end
        end
    end

    if e.meta and e.pending_avatar and (not e.meta.avatar_src or e.meta.avatar_src == "") then
        e.meta.avatar_src = e.pending_avatar
    end
    if e.meta and e.pending_ctx and not e.meta.ctx then
        e.meta.ctx = e.pending_ctx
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
        local job = ctx.job
        if not job or not job.messages then
            llm_busy = false
            pump_llm_queue()
            return
        end
        local rid = jn.llm.chat_async(job.messages, { timeout = cfg_num("llm_timeout", 60) })
        if not rid or rid == 0 then
            complete_llm_job(job)
            return
        end
        llm_last_at = os.time()
        llm_ctx[rid] = job
    end
end

function on_chat_response(req_id, content, err)
    local job = llm_ctx[req_id]
    if not job then return end
    llm_ctx[req_id] = nil
    local batch = job.batch

    if err and err ~= "" then
        local tries = (job.retries or 0) + 1
        local max_r = math.max(0, cfg_num("llm_max_retries", 3))
        if tries <= max_r and job.messages and jn.timer and jn.timer.after then
            job.retries = tries
            local backoff = 3 * (2 ^ (tries - 1))
            jn.log.warn(string.format("[model-summary] LLM 失败，%ds 后退避重试(%d/%d): %s", backoff, tries, max_r, tostring(err)))
            jn.timer.after(backoff, { action = "llm_retry", job = job })
            return
        end
        jn.log.warn("[model-summary] LLM 总结失败（降级无水印、不写缓存）: " .. tostring(err))
        complete_llm_job(job)
        return
    end

    local cleaned = (content or ""):gsub("```[%w]*\n?", ""):gsub("```", "")
    local parsed = jn.json.decode(cleaned)
    local usable = batch.llm_usable or {}
    batch.pending_content = batch.pending_content or {}

    if job.is_collection then
        local e = usable[job.idx]
        if e and type(parsed) == "table" then
            local ct = {
                type = parsed.type and tostring(parsed.type) or "",
                title = parsed.title and tostring(parsed.title) or "",
                desc_cn = parsed.desc_cn and tostring(parsed.desc_cn) or "",
                summary = parsed.summary and tostring(parsed.summary) or "",
                variants = parse_variants_map(parsed.variants),
                meta = e.meta,
            }
            e.llm = ct
            batch.pending_content[job.idx] = ct
        end
    else
        local results = (type(parsed) == "table" and type(parsed.models) == "table") and parsed.models or {}
        for _, r in ipairs(results) do
            if type(r) == "table" and r.index then
                local pos = tonumber(r.index)
                local real_idx = pos and job.indices and job.indices[pos]
                local e = real_idx and usable[real_idx]
                if e then
                    local ct = {
                        type = r.type and tostring(r.type) or "",
                        title = r.title and tostring(r.title) or "",
                        desc_cn = r.desc_cn and tostring(r.desc_cn) or "",
                        summary = r.summary and tostring(r.summary) or "",
                        meta = e.meta,
                    }
                    e.llm = ct
                    batch.pending_content[real_idx] = ct
                end
            end
        end
    end

    complete_llm_job(job)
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
    local max = cfg_num("max_models", 5)
    local entries, uncached, cached_usable = {}, {}, {}
    for _, e in ipairs(all) do
        if #entries >= max then break end
        local cached = model_cache_get(e)
        if cached then
            e.llm = cached
            e.meta = cached.meta
            e.card_url = cached.card_url
            if cached.collection then e.collection = cached.collection end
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

    local parsed = parse_urls(raw)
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
        batch.llm_usable = cached_usable
        start_cards(batch)
        return true, false
    end

    local to_submit = {}
    for _, idx in ipairs(uncached) do
        local e = entries[idx]
        local host = platform_host(e.kind)
        local proxy = platform_proxy(e.kind)
        local hdrs = platform_headers(e.kind)
        if e.sub == "collections" then
            if e.kind == "hf" then
                to_submit[#to_submit + 1] = { idx = idx, stage = "col_meta", url = "https://" .. host .. "/api/collections/" .. e.owner .. "/" .. e.repo, hdrs = hdrs, proxy = proxy }
            elseif common.is_ms_kind(e.kind) then
                to_submit[#to_submit + 1] = { idx = idx, stage = "col_page", url = "https://" .. host .. "/collections/" .. e.owner .. "/" .. e.repo, hdrs = hdrs, proxy = proxy }
            end
        elseif e.kind == "hf" then
            local slug = e.owner .. "/" .. e.repo
            local prefix = (e.sub == "datasets") and "datasets/" or (e.sub == "spaces" and "spaces/" or "")
            local api_path = (e.sub == "models") and ("/api/models/" .. slug) or ("/api/" .. e.sub .. "/" .. slug)
            to_submit[#to_submit + 1] = { idx = idx, stage = "meta", url = "https://" .. host .. api_path, hdrs = hdrs, proxy = proxy }
            to_submit[#to_submit + 1] = { idx = idx, stage = "readme", url = "https://" .. host .. "/" .. prefix .. slug .. "/raw/main/README.md", hdrs = hdrs, proxy = proxy }
            if e.sub == "models" then
                to_submit[#to_submit + 1] = { idx = idx, stage = "config", url = "https://" .. host .. "/" .. slug .. "/raw/main/config.json", hdrs = hdrs, proxy = proxy }
            end
            to_submit[#to_submit + 1] = { idx = idx, stage = "avatar_org", url = "https://" .. host .. "/api/organizations/" .. e.owner .. "/overview", hdrs = hdrs, proxy = proxy }
        elseif common.is_ms_kind(e.kind) then
            to_submit[#to_submit + 1] = { idx = idx, stage = "meta", url = "https://" .. host .. "/api/v1/" .. e.sub .. "/" .. e.owner .. "/" .. e.repo, hdrs = hdrs, proxy = proxy }
            if e.sub == "models" then
                to_submit[#to_submit + 1] = { idx = idx, stage = "config", url = "https://" .. host .. "/models/" .. e.owner .. "/" .. e.repo .. "/resolve/master/config.json", hdrs = hdrs, proxy = proxy }
            end
        end
    end

    batch.pending = #to_submit
    for _, r in ipairs(to_submit) do
        local rid = jn.http.get_async(r.url, { batch = batch, idx = r.idx, stage = r.stage }, r.hdrs, r.proxy)
        if not rid or rid == 0 then
            batch.pending = batch.pending - 1
        end
    end
    check_batch(batch)
    return true, false
end

jn.log.info("[model-summary] AI 模型/数据集总结插件已加载 (v1.1)")
