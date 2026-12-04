-- collection.lua — Hugging Face / ModelScope（含国际版）模型合集解析、变体聚簇去重与系列总览卡片生成

return function(jn, common, modeldb)
    local M = {}

    local trim = common.trim
    local truncate = common.truncate
    local escape_html = modeldb.escape_html

    -- ----------------------------------------------------------------
    -- 变体与量化后缀归一化
    -- ----------------------------------------------------------------
    local QUANT_PATTERNS = {
        { pat = "%-lco%-gguf$", tag = "LCO-GGUF" },
        { pat = "%-fp8%-dynamic$", tag = "FP8" },
        { pat = "%-fp8%-kv$", tag = "FP8" },
        { pat = "%-gguf$", tag = "GGUF" },
        { pat = "%-mlx$", tag = "MLX" },
        { pat = "%-gptq$", tag = "GPTQ" },
        { pat = "%-awq$", tag = "AWQ" },
        { pat = "%-exl3$", tag = "EXL3" },
        { pat = "%-exl2$", tag = "EXL2" },
        { pat = "%-litert$", tag = "LiteRT" },
        { pat = "%-onnx$", tag = "ONNX" },
        { pat = "%-coreml$", tag = "CoreML" },
        { pat = "%-trtllm$", tag = "TRT-LLM" },
        { pat = "%-tensorrt$", tag = "TensorRT" },
        { pat = "%-nvfp4$", tag = "NVFP4" },
        { pat = "%-fp8$", tag = "FP8" },
        { pat = "%-fp4$", tag = "FP4" },
        { pat = "%-int8$", tag = "INT8" },
        { pat = "%-int4$", tag = "INT4" },
        { pat = "%-nf4$", tag = "NF4" },
        { pat = "%-bnb$", tag = "BNB" },
        { pat = "%-bf16$", tag = "BF16" },
        { pat = "%-fp16$", tag = "FP16" },
        { pat = "%-w4a16$", tag = "W4A16" },
        { pat = "%-w8a8$", tag = "W8A8" },
        { pat = "%-4bit$", tag = "4bit" },
        { pat = "%-8bit$", tag = "8bit" },
        { pat = "%-(q%d+_[%w_]+)$", tag = nil },
        { pat = "%-(q%d+[%w]*)$", tag = nil },
    }

    local STAGE_PATTERNS = {
        { pat = "%-instruct$", tag = "Instruct" },
        { pat = "%-chat$", tag = "Chat" },
        { pat = "%-thinking$", tag = "Thinking" },
        { pat = "%-midtrain$", tag = "Midtrain" },
        { pat = "%-sft$", tag = "SFT" },
        { pat = "%-base$", tag = "Base" },
        { pat = "%-pt$", tag = "PT" },
        { pat = "%-rl$", tag = "RL" },
        { pat = "%-dpo$", tag = "DPO" },
        { pat = "%-grpo$", tag = "GRPO" },
        { pat = "%-distill$", tag = "Distill" },
        { pat = "%-dspark$", tag = "DSpark" },
        { pat = "%-preview$", tag = "Preview" },
    }

    local function strip_suffixes(name, patterns)
        local cur = tostring(name or "")
        local tags = {}
        while true do
            local low = cur:lower()
            local matched = false
            for _, rule in ipairs(patterns) do
                local s, e, cap = low:find(rule.pat)
                if s then
                    local tag = rule.tag or (cap and cap:upper()) or cur:sub(s + 1, e)
                    if tag and tag ~= "" then
                        table.insert(tags, 1, tag)
                    end
                    cur = cur:sub(1, s - 1)
                    matched = true
                    break
                end
            end
            if not matched or cur == "" then break end
        end
        return cur, tags
    end

    local function dedup_push(list, seen, v)
        if v and v ~= "" and not seen[v] then
            seen[v] = true
            list[#list + 1] = v
        end
    end

    local function repo_tail(id_or_name)
        local s = tostring(id_or_name or "")
        return s:match("([^/]+)$") or s
    end

    -- ----------------------------------------------------------------
    -- 平台合集响应解析（HF / ModelScope CN & AI）
    -- ----------------------------------------------------------------
    function M.parse_hf_collection(d, fallback_owner)
        if type(d) ~= "table" or type(d.items) ~= "table" then return nil end
        local owner_obj = type(d.owner) == "table" and d.owner or {}
        local av = trim(owner_obj.avatarUrl or "")
        local items = {}
        for _, it in ipairs(d.items) do
            if type(it) == "table" and it.id and it.id ~= "" then
                local it_type = tostring(it.type or it.repoType or "model"):lower()
                local o, r = tostring(it.id):match("^([^/]+)/([^/]+)$")
                if not o then o, r = tostring(it.author or fallback_owner or ""), tostring(it.id) end
                if av == "" and type(it.authorData) == "table" and type(it.authorData.avatarUrl) == "string" then
                    av = trim(it.authorData.avatarUrl)
                end
                items[#items + 1] = {
                    type = it_type,
                    id = o .. "/" .. r,
                    owner = o,
                    repo = r,
                    pipeline = type(it.pipeline_tag) == "string" and it.pipeline_tag or nil,
                    downloads = tonumber(it.downloads) or 0,
                    likes = tonumber(it.likes) or 0,
                    note = type(it.note) == "table" and it.note.text or (type(it.note) == "string" and it.note or nil),
                }
            end
        end
        return {
            title = trim(d.title or d.slug or ""),
            desc = trim(d.description or ""),
            owner_name = trim(owner_obj.fullname or owner_obj.name or fallback_owner or ""),
            avatar_url = av,
            total_count = #items,
            items = items,
        }
    end

    function M.parse_ms_detail_html(html)
        if type(html) ~= "string" or html == "" then return nil end
        local raw_lit = html:match('window%.__detail_data__%s*=%s*(".-")%s*;')
        if not raw_lit then return nil end
        local json_str = jn.json.decode(raw_lit)
        if type(json_str) ~= "string" then return nil end
        local d = jn.json.decode(json_str)
        if type(d) ~= "table" or not d.Fid or d.Fid == "" then return nil end
        local org = type(d.Organization) == "table" and d.Organization or {}
        local av = trim(org.Avatar or "")
        if av == "" and type(d.Avatar) == "string" then av = trim(d.Avatar) end
        return {
            fid = tostring(d.Fid),
            title = trim(d.Name or ""),
            desc = trim(d.Description or ""),
            owner_name = trim(org.CnName or org.Name or d.Owner or ""),
            avatar_url = av,
            total_count = tonumber(d.ElementCount or d.ElementTypeTotal) or 0,
        }
    end

    function M.parse_ms_elements(d, fallback_owner)
        if type(d) ~= "table" then return {} end
        local ce = type(d.CollectionElements) == "table" and d.CollectionElements or {}
        local list = type(ce.CollectionElementVoList) == "table" and ce.CollectionElementVoList or {}
        local items = {}
        for _, it in ipairs(list) do
            if type(it) == "table" then
                local et = tostring(it.ElementType or "model"):lower()
                local ei = type(it.ElementInfo) == "table" and it.ElementInfo or {}
                local ann = trim(it.Annotation or "")
                local owner, repo, dl, likes = fallback_owner or "", "", 0, 0
                if et == "model" then
                    owner = trim(ei.ModelPath or fallback_owner or "")
                    repo = trim(ei.ModelName or "")
                    dl = tonumber(ei.ModelDownloads) or 0
                    likes = tonumber(ei.ModelLikes) or 0
                elseif et == "dataset" then
                    owner = trim(ei.DatasetNamespace or ei.DatasetOwner or fallback_owner or "")
                    repo = trim(ei.DatasetName or "")
                    dl = tonumber(ei.DatasetDownloads) or 0
                    likes = tonumber(ei.DatasetLikes) or 0
                elseif et == "studio" then
                    owner = trim(ei.StudioNamespace or ei.StudioPath or fallback_owner or "")
                    repo = trim(ei.StudioName or "")
                    dl = tonumber(ei.StudioDownloads) or 0
                    likes = tonumber(ei.StudioLikes) or 0
                end
                if repo ~= "" then
                    if repo:find("/", 1, true) then
                        local o2, r2 = repo:match("^([^/]+)/([^/]+)$")
                        if o2 and r2 then owner, repo = o2, r2 end
                    end
                    local norm_type = (et == "studio") and "space" or et
                    items[#items + 1] = {
                        type = norm_type,
                        id = (owner ~= "" and (owner .. "/" .. repo) or repo),
                        owner = owner,
                        repo = repo,
                        downloads = dl,
                        likes = likes,
                        note = (ann ~= "") and ann or nil,
                    }
                end
            end
        end
        return items
    end

    -- ----------------------------------------------------------------
    -- 聚簇主线型号与变体，挑选最多 max_reps 个代表仓库补全详情
    -- ----------------------------------------------------------------
    function M.cluster_collection(col, max_reps)
        max_reps = math.max(1, tonumber(max_reps) or 5)
        local items = col.items or {}
        local models, datasets, spaces = {}, {}, {}
        local total_dl, total_likes = 0, 0
        for _, it in ipairs(items) do
            total_dl = total_dl + (tonumber(it.downloads) or 0)
            total_likes = total_likes + (tonumber(it.likes) or 0)
            if it.type == "dataset" then
                datasets[#datasets + 1] = it
            elseif it.type == "space" or it.type == "studio" then
                spaces[#spaces + 1] = it
            else
                models[#models + 1] = it
            end
        end

        local families, fam_map = {}, {}
        for _, m in ipairs(models) do
            local rname = m.repo ~= "" and m.repo or repo_tail(m.id)
            local after_q, qtags = strip_suffixes(rname, QUANT_PATTERNS)
            local base_stem, stags = strip_suffixes(after_q, STAGE_PATTERNS)
            if base_stem == "" then base_stem = rname end
            local fkey = base_stem:lower()
            local fam = fam_map[fkey]
            if not fam then
                fam = {
                    key = fkey,
                    name = base_stem,
                    items = {},
                    quant_tags = {},
                    quant_seen = {},
                    stage_tags = {},
                    stage_seen = {},
                    downloads = 0,
                    likes = 0,
                    primary = nil,
                }
                fam_map[fkey] = fam
                families[#families + 1] = fam
            end
            fam.items[#fam.items + 1] = m
            fam.downloads = fam.downloads + (tonumber(m.downloads) or 0)
            fam.likes = fam.likes + (tonumber(m.likes) or 0)
            for _, qt in ipairs(qtags) do dedup_push(fam.quant_tags, fam.quant_seen, qt) end
            for _, st in ipairs(stags) do dedup_push(fam.stage_tags, fam.stage_seen, st) end

            local is_quant = (#qtags > 0)
            local is_stage = (#stags > 0)
            local score = (is_quant and 0 or 1000000) + (is_stage and 0 or 500000)
                + (tonumber(m.likes) or 0) * 10 + (tonumber(m.downloads) or 0) - #rname
            m._score = score
            m._is_quant = is_quant
            m._is_stage = is_stage
            if not fam.primary or score > (fam.primary._score or -1) then
                fam.primary = m
            end
        end

        -- 为主要家族选取最多 max_reps 个代表仓库（按出现顺序保留主干对比结构）
        local reps = {}
        local fam_indices = {}
        for idx in ipairs(families) do fam_indices[#fam_indices + 1] = idx end
        if #fam_indices > max_reps then
            table.sort(fam_indices, function(a, b)
                return (families[a].likes * 10 + families[a].downloads) > (families[b].likes * 10 + families[b].downloads)
            end)
            local keep = {}
            for i = 1, max_reps do keep[fam_indices[i]] = true end
            fam_indices = {}
            for idx in ipairs(families) do
                if keep[idx] then fam_indices[#fam_indices + 1] = idx end
            end
        end
        for _, idx in ipairs(fam_indices) do
            local fam = families[idx]
            if fam.primary then
                fam.rep = {
                    fam_idx = idx,
                    owner = fam.primary.owner,
                    repo = fam.primary.repo,
                    id = fam.primary.id,
                    pipeline = fam.primary.pipeline,
                    downloads = fam.downloads,
                    likes = fam.likes,
                    meta = nil,
                    readme = nil,
                    ctx = nil,
                }
                fam.rep_ref = fam.rep
                reps[#reps + 1] = fam.rep
            end
        end

        col.models = models
        col.datasets = datasets
        col.spaces = spaces
        col.families = families
        col.reps = reps
        col.total_downloads = total_dl
        col.total_likes = total_likes
        if (col.total_count or 0) < #items then col.total_count = #items end
        return col
    end

    -- ----------------------------------------------------------------
    -- LLM 提示词组装（README 自动去重，不向 LLM 重复喂同一份文档）
    -- ----------------------------------------------------------------
    function M.llm_system_prompt(min_c, max_c)
        local p = [[你是中文 AI 模型与开源合集（Collection）总结助手。请结合合集目录结构、代表模型真实参数（config.json / safetensors）与去重后的 README 文档，输出整套合集的精准总结。
铁律：仅基于输入的真实数据与 README 总结，禁止编造 benchmark 数字、参数量或定价，禁止输出“未提及/未给出”等套话。
输出字段规范：
- type: 精准短标签，如 "系列模型合集 · MoE"、"多尺寸合集 · VLM"、"单模型衍生合集"。
- title: 一句话中文定位（≤50字）。
- desc_cn: 适合卡片展示的简洁中文简介（1~2句，≤110字）。
- summary: 概括核心架构与能力、不同尺寸/训练阶段变体与量化版本之间的差异和选型建议（__MIN__~__MAX__字）。
- variants: 数组，为输入列出的每个主线模型（按 name 原样匹配）给出 ≤20 字的中文定位短语，例如 [{"name":"Qwen3.8-Flash-Next","role":"轻量极速版 · 端侧/低延迟"}]。

严格只输出 JSON（不要 markdown 代码块）：
{"type":"类型标签","title":"一句话中文定位","desc_cn":"卡片简洁中文简介","summary":"合集核心总结与选型建议","variants":[{"name":"模型名","role":"≤20字中文定位"}]}]]
        return p:gsub("__MIN__", tostring(min_c)):gsub("__MAX__", tostring(max_c))
    end

    local function readme_sig(s)
        local t = trim(s):gsub("%s+", " ")
        if t == "" then return "" end
        return tostring(#t) .. ":" .. t:sub(1, 320) .. "|" .. t:sub(-240)
    end

    function M.collection_input_for_llm(e, idx, max_readme_total)
        local col = e.collection or {}
        local parts = {
            string.format("【合集 %d · 平台=%s】", idx, common.platform_label(e.kind)),
            "合集名称：" .. ((col.title and col.title ~= "") and col.title or (e.owner .. "/" .. e.repo)),
            "合集链接：" .. e.url,
            string.format("收录统计：共 %d 项（模型 %d / 数据集 %d / 在线应用 %d）",
                col.total_count or #(col.items or {}), #(col.models or {}), #(col.datasets or {}), #(col.spaces or {})),
        }
        if col.desc and col.desc ~= "" then
            parts[#parts + 1] = "合集简介：" .. col.desc
        end

        parts[#parts + 1] = "\n【已聚簇主线型号与变体结构】"
        for i, fam in ipairs(col.families or {}) do
            local rep = fam.rep_ref
            local rm = rep and rep.meta or {}
            local rep_entry = rep and { owner = rep.owner, repo = rep.repo, sub = "models", meta = rm, readme = rep.readme } or nil
            local pstr = rep_entry and modeldb.model_params(rep_entry, nil) or "—"
            local ctxn = rep_entry and modeldb.model_ctx(rep_entry, nil) or nil
            local cstr = ctxn and modeldb.fmt_context(ctxn) or "—"
            local ext = {}
            if #fam.stage_tags > 0 then ext[#ext + 1] = "阶段/适配=" .. table.concat(fam.stage_tags, "/") end
            if #fam.quant_tags > 0 then ext[#ext + 1] = "量化/格式=" .. table.concat(fam.quant_tags, "/") end
            local meta_note = (#ext > 0) and ("（" .. table.concat(ext, "；") .. "）") or ""
            parts[#parts + 1] = string.format("%d. %s | 参数=%s | 上下文=%s%s", i, fam.name, pstr, cstr, meta_note)
        end
        if #(col.datasets or {}) > 0 then
            local dnames = {}
            for _, d in ipairs(col.datasets) do dnames[#dnames + 1] = d.repo end
            parts[#parts + 1] = "附带数据集：" .. table.concat(dnames, ", ")
        end
        if #(col.spaces or {}) > 0 then
            local snames = {}
            for _, s in ipairs(col.spaces) do snames[#snames + 1] = s.repo end
            parts[#parts + 1] = "在线体验应用：" .. table.concat(snames, ", ")
        end

        local reps = col.reps or {}
        local budget_each = math.max(3000, math.floor((tonumber(max_readme_total) or 30000) / math.max(1, #reps)))
        local seen_sig = {}
        parts[#parts + 1] = "\n【代表模型官方文档（已自动去重）】"
        for _, rep in ipairs(reps) do
            local rm = rep.meta or {}
            local header = string.format("--- %s (pipeline=%s, license=%s) ---",
                rep.id, tostring(rm.pipeline or rep.pipeline or ""), tostring(rm.license or ""))
            parts[#parts + 1] = header
            if rm.desc and rm.desc ~= "" then
                parts[#parts + 1] = "简介：" .. rm.desc
            end
            if rep.readme and rep.readme ~= "" then
                local sig = readme_sig(rep.readme)
                if seen_sig[sig] then
                    parts[#parts + 1] = "README：与 " .. seen_sig[sig] .. " 共用同一份模型说明（跳过重复正文）"
                else
                    seen_sig[sig] = rep.id
                    parts[#parts + 1] = "README：\n" .. truncate(rep.readme, budget_each)
                end
            end
        end
        return table.concat(parts, "\n")
    end

    -- ----------------------------------------------------------------
    -- 文本播报 & C-1 系列总览卡片 HTML 填充
    -- ----------------------------------------------------------------
    local function fam_specs(fam)
        local rep = fam.rep_ref
        local rm = rep and rep.meta or {}
        local fake_e = rep and { owner = rep.owner, repo = rep.repo, sub = "models", meta = rm, readme = rep.readme }
            or { owner = "", repo = fam.name, sub = "models", meta = { name = fam.name } }
        local mi = modeldb.find((rep and rep.id) or fam.name)
        local pval, pknown = modeldb.model_params(fake_e, mi)
        local ctxn = modeldb.model_ctx(fake_e, mi)
        local cval = ctxn and modeldb.fmt_context(ctxn) or nil
        return pknown and pval or nil, cval, rm.license, rm.pipeline, mi
    end

    function M.compose_text(e)
        local col = e.collection or {}
        local llm = type(e.llm) == "table" and e.llm or {}
        local has_llm = common.has_valid_llm(e)
        local wm = has_llm and common.WATERMARK or ""
        local title = (col.title and col.title ~= "") and col.title or (e.owner .. "/" .. e.repo)

        local lines = {
            string.format("🗂️ %s（合集 · 共 %d 项）%s", title, col.total_count or #(col.items or {}), wm),
        }
        local headline = (llm.title and llm.title ~= "" and llm.title) or (llm.desc_cn and llm.desc_cn ~= "" and llm.desc_cn)
        if headline and headline ~= "" then
            lines[#lines + 1] = "📝 " .. headline
        end
        local summary = (llm.summary and llm.summary ~= "" and llm.summary) or col.desc or ""
        if summary ~= "" then
            lines[#lines + 1] = summary
        end

        local roles = type(llm.variants) == "table" and llm.variants or {}
        local fams = col.families or {}
        if #fams > 0 then
            lines[#lines + 1] = "📦 收录型号与变体："
            local cap = math.min(#fams, 8)
            for i = 1, cap do
                local fam = fams[i]
                local pval, cval = fam_specs(fam)
                local spec_parts = {}
                if pval then spec_parts[#spec_parts + 1] = pval end
                if cval then spec_parts[#spec_parts + 1] = cval end
                local spec_txt = (#spec_parts > 0) and (" [" .. table.concat(spec_parts, " · ") .. "]") or ""
                local tags = {}
                if #fam.stage_tags > 0 then tags[#tags + 1] = "变体:" .. table.concat(fam.stage_tags, "/") end
                if #fam.quant_tags > 0 then tags[#tags + 1] = "量化:" .. table.concat(fam.quant_tags, "/") end
                local r = roles[fam.name:lower()]
                local role_txt = (r and r ~= "") and (" — " .. r) or ""
                local tail = (#tags > 0) and ("（" .. table.concat(tags, "；") .. "）") or ""
                lines[#lines + 1] = "• " .. fam.name .. spec_txt .. role_txt .. tail
            end
            if #fams > cap then
                lines[#lines + 1] = string.format("• …另有 %d 个系列型号", #fams - cap)
            end
        end
        if #(col.spaces or {}) > 0 then
            local sn = {}
            for i, s in ipairs(col.spaces) do
                if i > 3 then break end
                sn[#sn + 1] = s.repo
            end
            lines[#lines + 1] = "🚀 在线应用：" .. table.concat(sn, " / ")
        end
        if #(col.datasets or {}) > 0 then
            local dn = {}
            for i, d in ipairs(col.datasets) do
                if i > 3 then break end
                dn[#dn + 1] = d.repo
            end
            lines[#lines + 1] = "📊 配套数据集：" .. table.concat(dn, " / ")
        end
        lines[#lines + 1] = e.url
        return table.concat(lines, "\n")
    end

    function M.fill_collection_template(tpl, e)
        local col = e.collection or {}
        local m = e.meta or {}
        local llm = type(e.llm) == "table" and e.llm or {}
        local fams = col.families or {}
        local cat_tag = (llm.type and llm.type ~= "" and llm.type) or "Collection · 模型合集"

        local chips = {}
        if #(col.models or {}) > 0 then chips[#chips + 1] = string.format('<span class="mod-chip">%d 模型</span>', #col.models) end
        if #(col.datasets or {}) > 0 then chips[#chips + 1] = string.format('<span class="mod-chip">%d 数据集</span>', #col.datasets) end
        if #(col.spaces or {}) > 0 then chips[#chips + 1] = string.format('<span class="mod-chip">%d Demo</span>', #col.spaces) end

        -- 汇总 4 格核心规格
        local p_list, c_list, lic_got, pipe_got, first_mi = {}, {}, nil, nil, nil
        local seen_p, seen_c = {}, {}
        for _, fam in ipairs(fams) do
            local pval, cval, lic, pipe, mi = fam_specs(fam)
            if pval and not seen_p[pval] then
                seen_p[pval] = true
                p_list[#p_list + 1] = pval:gsub("%b()", "")
            end
            if cval and not seen_c[cval] then
                seen_c[cval] = true
                c_list[#c_list + 1] = cval
            end
            if not lic_got and lic and lic ~= "" then lic_got = lic end
            if not pipe_got and pipe and pipe ~= "" then pipe_got = pipe end
            if not first_mi and mi then first_mi = mi end
        end
        local param_summary = (#p_list == 1) and (select(1, fam_specs(fams[1])) or p_list[1])
            or ((#p_list > 1) and table.concat(p_list, " / ") or (pipe_got or "多型号合集"))
        if #p_list > 3 then
            param_summary = p_list[1] .. " ~ " .. p_list[#p_list]
        end
        local ctx_summary = (#c_list == 1) and c_list[1]
            or ((#c_list > 1) and table.concat(c_list, "/") or (pipe_got or "系列合集"))

        local dl_like = modeldb.fmt_count(col.total_downloads or 0) .. " / " .. modeldb.fmt_count(col.total_likes or 0)
        local spec_cells = {
            modeldb.spec_cell("覆盖规格", param_summary, "accent"),
            modeldb.spec_cell("上下文窗口", ctx_summary, ""),
            modeldb.spec_cell("开源协议", lic_got or "详见仓库", ""),
            modeldb.spec_cell("合集下载 / 点赞", dl_like, ""),
        }

        -- 构建变体矩阵区块
        local roles = type(llm.variants) == "table" and llm.variants or {}
        local vrows = {}
        local row_cap = math.min(#fams, 8)
        for i = 1, row_cap do
            local fam = fams[i]
            local pval, cval = fam_specs(fam)
            local sp = {}
            if pval then sp[#sp + 1] = pval end
            if cval then sp[#sp + 1] = cval end
            local spec_html = (#sp > 0) and ('<span class="var-spec">' .. escape_html(table.concat(sp, " · ")) .. '</span>') or ""
            local role = roles[fam.name:lower()]
            local role_html = (role and role ~= "") and ('<span class="var-role">' .. escape_html(role) .. '</span>') or ""

            local pills = {}
            for j, st in ipairs(fam.stage_tags) do
                if j > 4 then break end
                pills[#pills + 1] = '<span class="var-pill stage">' .. escape_html(st) .. '</span>'
            end
            for j, qt in ipairs(fam.quant_tags) do
                if j > 5 then break end
                pills[#pills + 1] = '<span class="var-pill quant">' .. escape_html(qt) .. '</span>'
            end
            if #pills == 0 and #fam.items == 1 then
                pills[#pills + 1] = '<span class="var-pill">主模型</span>'
            end
            vrows[#vrows + 1] = '<div class="var-row"><div class="var-left"><span class="var-name">'
                .. escape_html(fam.name) .. '</span>' .. spec_html .. role_html
                .. '</div><div class="var-pills">' .. table.concat(pills) .. '</div></div>'
        end
        if #fams > row_cap then
            vrows[#vrows + 1] = string.format('<div class="note-line">另有 %d 个系列型号（共 %d 项收录于合集）</div>',
                #fams - row_cap, col.total_count or #(col.items or {}))
        end

        if #(col.spaces or {}) > 0 or #(col.datasets or {}) > 0 then
            local extra_pills = {}
            for idx, s in ipairs(col.spaces) do
                if idx > 3 then break end
                extra_pills[#extra_pills + 1] = '<span class="var-pill demo">Demo · ' .. escape_html(s.repo) .. '</span>'
            end
            for idx, d in ipairs(col.datasets) do
                if idx > 3 then break end
                extra_pills[#extra_pills + 1] = '<span class="var-pill">Dataset · ' .. escape_html(d.repo) .. '</span>'
            end
            vrows[#vrows + 1] = '<div class="var-row"><div class="var-left"><span class="var-name">配套资源</span></div><div class="var-pills">'
                .. table.concat(extra_pills) .. '</div></div>'
        end

        local sections = {}
        if #vrows > 0 then
            sections[#sections + 1] = string.format(
                '<div class="col-variants"><div class="col-var-head"><span>系列规格与变体矩阵</span><span>共 %d 个主线 · %d 仓库</span></div>%s</div>',
                #fams, #col.models, table.concat(vrows))
        end
        local pricing = first_mi and modeldb.build_pricing_rows(e, first_mi) or ""
        if pricing ~= "" then
            sections[#sections + 1] = '<div class="bottom-rows">' .. pricing .. '</div>'
        end

        local desc = (llm.desc_cn and llm.desc_cn ~= "" and llm.desc_cn)
            or (llm.title and llm.title ~= "" and llm.title)
            or (col.desc ~= "" and col.desc)
            or (llm.summary and llm.summary ~= "" and llm.summary)
            or ""
        local repo_title = (col.title and col.title ~= "") and col.title or e.repo

        local data = {
            TAG_CLS = "violet",
            CATEGORY_TAG = escape_html(cat_tag),
            MOD_CHIPS = table.concat(chips),
            PLATFORM_BADGE = modeldb.platform_badge_html(e),
            OWNER = escape_html(col.owner_name ~= "" and col.owner_name or e.owner),
            REPO = escape_html(repo_title),
            DESC = escape_html(desc),
            AVATAR_BLOCK = modeldb.avatar_block_html(e, m),
            SPECS_HTML = table.concat(spec_cells),
            BOTTOM_SECTION = table.concat(sections),
        }
        local out = tpl
        for k, v in pairs(data) do
            out = out:gsub("{{" .. k .. "}}", function() return tostring(v) end)
        end
        return out
    end

    return M
end
