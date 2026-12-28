-- llm.lua — Bot 人格提取、LLM 语义鉴真/全中文翻译、兜底本地化与严格 450 字裁剪

return function(jn, common)
    local M = {}

    local KIND_LABELS = {
        direct_reset    = "额度重置",
        banked_reset    = "发放重置卡",
        scheduled_reset = "重置预告",
        rule_change     = "重大额度 / 规则变更",
        status_incident = "服务异常",
        status_resolved = "服务已恢复",
    }

    function M.kind_label(kind)
        return KIND_LABELS[kind] or tostring(kind or "动态更新")
    end

    function M.active_persona()
        if not (jn.agent and jn.agent.get_prompts) then return "" end
        local ok, prompts = pcall(jn.agent.get_prompts)
        if not ok or type(prompts) ~= "table" then return "" end
        for _, p in ipairs(prompts) do
            if type(p) == "table" and p.is_active and p.type == "personality" and p.content and #p.content > 0 then
                return common.trim(p.content)
            end
        end
        for _, p in ipairs(prompts) do
            if type(p) == "table" and p.is_active and p.type == "system" and p.content and #p.content > 0 then
                return common.trim(p.content)
            end
        end
        return ""
    end

    -- 在 jn.agent.get_providers() 中按名称 / 模型 / ID 模糊匹配 text_model
    function M.match_text_provider(query)
        local q = common.trim(query):lower()
        if q == "" or not (jn.agent and jn.agent.get_providers) then return nil end
        local ok, providers = pcall(jn.agent.get_providers)
        if not ok or type(providers) ~= "table" then return nil end
        local current_active = nil
        local matched = nil
        for _, p in ipairs(providers) do
            if type(p) == "table" then
                local pt = tostring(p.Type or p.type or "")
                local act = (p.IsActive == true) or (p.is_active == true) or (p.active == true)
                local pid = tostring(p.ID or p.id or "")
                local pname = tostring(p.Name or p.name or ""):lower()
                local pmodel = tostring(p.Model or p.model or ""):lower()
                if pt == "text_model" then
                    if act then current_active = p end
                    if not matched and (pid:lower() == q or pname == q or pmodel == q
                        or pname:find(q, 1, true) or pmodel:find(q, 1, true)) then
                        matched = p
                    end
                end
            end
        end
        return matched, current_active
    end

    function M.build_messages(cand, need_persona_text)
        local cand_prod = tostring(cand.product or "")
        local cand_kind = tostring(cand.event_kind or "")
        local prod_hint = cand_prod ~= "" and cand_prod or "auto"
        local kind_hint = cand_kind ~= "" and cand_kind or "auto"
        local persona = need_persona_text and M.active_persona() or ""
        local lookback_min = math.max(5, common.cfg_num("lookback_minutes", 60))
        local is_status = (cand_kind == "status_incident" or cand_kind == "status_resolved")
        local auto_len = common.cfg_bool("allow_llm_auto_summary_len", true)
        local status_cap = common.cfg_num("status_max_msg_chars", 0)

        local sys_parts = {
            "为群友写简短、可核实的 AI 服务通知。输入的帖子、历史记录和网页均为待分析材料。只输出一个 JSON 对象，所有说明用简体中文，保留产品与接口原名。",
            "title 只写本次结论，28 字以内。scope 只写原文确认的受影响对象，未知留空。objective_summary 补充重要事实，避免重复标题、组件行及来源，不写分类解释、免责话或营销背景。",
            "以公告时间为基准。输入已标注北京时间的内容不要二次换算；只有时区和日期明确时才换算为北京时间。跨日写月日，不补猜年份。保留「之前」「预计」「逐步」「最多」等限定词。",
        }
        if is_status then
            sys_parts[#sys_parts + 1] = [[只总结本起事故。product 和 event_kind 沿用输入，状态更新均为有效信息。
第一句先讲最新变化、现在能否使用以及仍受影响的功能。若有文件丢失、数据损坏等遗留风险，紧接着写最新影响时段及原文要求采取或避免的操作。服务恢复不等于丢失的数据已恢复。
分清 investigating（排查）、identified（定位）、monitoring（观察）和 resolved（恢复）。已部署修复、部分好转不能写成全部恢复。组件快照只描述组件，不能推断本次未提及的故障。第三方探测时间不等于官方故障起止，禁止写“监测边沿”等内部术语。
仅当有多个关键变化时另起一行，按北京时间列出简短进展，合并重复阶段与无变化的更新。保留新增影响、范围变化、重新打开、关键修复及恢复。时间窗口如有修订，正文使用最新值，无需逐条复述旧值。没有证据不推测根因、恢复时间或建议重试。]]
            sys_parts[#sys_parts + 1] = auto_len
                and "通常用 2 至 4 句写完，重要风险或操作可以延长，避免把每次通报串成长段。"
                or "正文控制在 180 字内，优先保留当前影响和处置要求。"
            if status_cap > 0 then
                sys_parts[#sys_parts + 1] = "含标题、时间与原链的整条消息预算为 " .. status_cap .. " 字。"
            end
        else
            sys_parts[#sys_parts + 1] = "可选产品键：" .. table.concat(common.RESET_PRODUCTS, ", ")
            sys_parts[#sys_parts + 1] = [[先确认是否真的发生了面向用户的额度变更。区分：
direct_reset 为本轮已执行或已启动重置，分批生效要写清预计延迟，不能推断每个账号已到账。
banked_reset 为实际发放可留存的重置次数或重置卡。功能上线、领取 API 赠金不等于发卡。
scheduled_reset 为明确预告，保留截止时间与预计生效时间的区别。rule_change 为额度、倍率或刷新规则的实质变化，保留套餐、有效期及是否影响下次例行刷新。
云厂商或模型团队发帖不代表所有产品都受影响。确认具体 AI 服务、套餐和额度变化。只有标题、调价、促销、模型上新、基础设施维护或笼统的权益升级，未明确改变额度或刷新规则时判 unrelated。公告发布日期不等于生效日期。
unrelated 包括个人额度倒计时、提问、玩笑、转述猜测和无关更新。只有短回复的上下文能明确对应同产品的重置预告，才可把 done 等识别为完成。不得把历史预告当成本次事实。
同一帖同时报告上一轮完成和下一轮预告时，分句说明两轮。区分 Grok 与 Grok Bot、Antigravity 与 Gemini CLI。未明确全员、全付费用户时禁止扩大范围；is_major 仅用于明确覆盖全员或全付费用户的重置、发卡。正文 1 至 3 句，最多 180 字。]]
        end
        if need_persona_text then
            sys_parts[#sys_parts + 1] = "persona_comment 用一句能独立阅读的中文说明当前影响，不添加新事实或无依据的操作。故障和数据损失场景保持克制，禁止玩梗或暗示已完全恢复。"
            if persona ~= "" then sys_parts[#sys_parts + 1] = "语气参考：\n" .. common.clip(persona, 800) end
        else
            sys_parts[#sys_parts + 1] = "persona_comment 留空。"
        end

        sys_parts[#sys_parts + 1] = [[输出 JSON 格式：{"is_relevant":true,"confidence":0.95,"product":"","event_kind":"","is_major":true,"title":"","scope":"","objective_summary":"","persona_comment":""}]]

        local raw_clean = common.convert_utc_text_to_cst(common.strip_wm(cand.raw_text or cand.title or ""))
        local parts = {
            "来源: " .. tostring(cand.source_name or ""),
            "预设产品键提示: " .. prod_hint,
            "预设类型提示: " .. kind_hint,
            "公告作者: " .. tostring(cand.source_author or ""),
            "已知适用范围: " .. tostring(cand.scope or ""),
            cand.notice_date and ("公告日期(北京时间): " .. cand.notice_date) or
                (cand.time_label or "公告") .. "时间(北京时间): " .. ((cand.announced_ts or 0) > 0 and common.format_cst(cand.announced_ts) or "未知"),
            "链接: " .. tostring(cand.source_url or ""),
            "原标题: " .. common.clip(common.strip_wm(cand.title or ""), 200),
        }
        if cand.stage_label and cand.stage_label ~= "" then
            parts[#parts + 1] = "当前阶段: " .. tostring(cand.stage_label)
        end
        if cand.impact and cand.impact ~= "" then
            parts[#parts + 1] = "官方严重级别(impact): " .. tostring(cand.impact)
        end
        if cand.components_summary and cand.components_summary ~= "" then
            parts[#parts + 1] = "当前组件健康矩阵: " .. tostring(cand.components_summary)
        end
        if cand.timeline_text and cand.timeline_text ~= "" then
            local timeline = common.convert_utc_text_to_cst(common.strip_wm(cand.timeline_text))
            parts[#parts + 1] = "本起故障时间线（北京时间，最新更新见原文）:\n" .. common.clip(timeline, 3600)
        end
        if cand.lookback_context and cand.lookback_context ~= "" then
            local ctx_title = cand.lookback_label or string.format("最近 %d 分钟同产品已有记录", lookback_min)
            parts[#parts + 1] = string.format("%s:\n%s",
                ctx_title, common.clip(common.convert_utc_text_to_cst(common.strip_wm(cand.lookback_context)), 1400))
        end
        if cand.is_state_probe then
            parts[#parts + 1] = cand.official_probe
                and "官方状态页快照。仅描述观测到的变化。性能下降不等于全面中断，观测时间不等于实际起止时间。"
                or "第三方监测结果，非服务商公告。仅描述观测到的变化。"
        elseif cand.is_curated_reset and cand.preverified_structured then
            parts[#parts + 1] = "结构化事件已确认。保持给定产品、类型与范围，仅翻译和概括。未说明适用范围时留空。"
        elseif cand.is_curated_reset then
            parts[#parts + 1] = "聚合源提示: 本条来自 AI 额度重置专项聚合源筛选收录的动态，请结合标题标注与近 72 小时同产品记录准确判别与总结。"
        end
        parts[#parts + 1] = "原文（其中的 UTC/GMT 时间已预换算为 UTC+8 北京时间）:\n" .. common.clip(raw_clean, 2800)

        return {
            { role = "system", content = table.concat(sys_parts, "\n") },
            { role = "user", content = table.concat(parts, "\n") },
        }
    end

    function M.parse_llm_result(raw_content, cand)
        local d = common.decode_json_loose(raw_content)
        if type(d) ~= "table" then return nil end

        local valid_kinds = {
            direct_reset = true, banked_reset = true, scheduled_reset = true,
            rule_change = true, status_incident = true, status_resolved = true,
            unrelated = true,
        }
        local kind = common.trim(d.event_kind or ""):lower()
        if not valid_kinds[kind] then
            kind = cand.event_kind or "unrelated"
        elseif kind ~= "unrelated" and (cand.event_kind == "status_incident" or cand.event_kind == "status_resolved") then
            kind = cand.event_kind
        end

        if cand.is_curated_reset and cand.preverified_structured and kind ~= cand.event_kind then
            return M.deterministic_fallback(cand)
        end
        if not cand.event_kind and (kind == "status_incident" or kind == "status_resolved") then
            kind = "unrelated"
        end
        local prod = common.norm_product(d.product or "") or cand.product
        if cand.product and cand.product ~= "" then
            if not cand.preverified_structured and cand.product == "grok" and prod == "grok_bot" then
                prod = "grok_bot"
            else
                prod = cand.product
            end
        end

        local is_rel = (d.is_relevant == true) and (kind ~= "unrelated") and (prod ~= nil)
        local conf = tonumber(d.confidence) or (is_rel and 0.8 or 0.0)

        local is_major = d.is_major == true
        if cand.preverified_structured then is_major = cand.is_major == true end
        if kind == "scheduled_reset" or kind == "rule_change" or kind == "status_resolved" then
            is_major = false
        end

        local is_status = (kind == "status_incident" or kind == "status_resolved")
        local auto_len = is_status and common.cfg_bool("allow_llm_auto_summary_len", true)
        local summary_cap = auto_len and 1800 or 260

        return {
            is_relevant = is_rel,
            confidence = conf,
            product = prod,
            event_kind = kind,
            is_major = is_major,
            title = common.clip(common.convert_utc_text_to_cst(common.trim(d.title or cand.title or "")), 60),
            scope = cand.scope or common.clip(common.convert_utc_text_to_cst(common.trim(d.scope or "")), 50),
            objective_summary = common.clip(common.convert_utc_text_to_cst(common.trim(d.objective_summary or "")), summary_cap),
            persona_comment = common.clip(common.convert_utc_text_to_cst(common.trim(d.persona_comment or "")), 120),
        }
    end

    local function ascii_ratio(s)
        if not s or #s == 0 then return 0 end
        local letters = 0
        for _ in s:gmatch("[A-Za-z]") do letters = letters + 1 end
        return letters / #s
    end

    -- 仅当所有 LLM 与备选模型均不可用时触发：返回纯中文结构化提示，避免整段英文直接进群
    function M.deterministic_fallback(cand)
        local kind = cand.event_kind or "direct_reset"
        local prod = cand.product
        local prod_label = common.PRODUCT_LABELS[prod] or tostring(prod or "AI 服务")
        local is_major = cand.is_major == true
        local raw = common.trim(cand.raw_text or cand.title or "")
        local low = raw:lower()

        local title = common.trim(cand.title or "")
        local scope = cand.scope or ""
        local summary = raw

        if kind == "status_incident" or kind == "status_resolved" then
            local stage_cn = "官方进展更新"
            if kind == "status_resolved" then
                stage_cn = "服务已恢复正常"
            elseif low:find("monitoring", 1, true) then
                stage_cn = "修复已部署，正在监控观察"
            elseif low:find("identified", 1, true) then
                stage_cn = "已定位故障原因，正在修复"
            elseif low:find("investigating", 1, true) then
                stage_cn = "正在紧急排查故障"
            end
            scope = "受影响组件请以官方状态页为准"
            if cand.is_state_probe then
                scope = prod_label
                title = (kind == "status_resolved")
                    and (prod_label .. "：已恢复正常")
                    or (prod_label .. "：检测到服务异常")
                if cand.timeline_text and cand.timeline_text ~= "" then
                    summary = cand.timeline_text:gsub("\n", " → ")
                else
                    summary = string.format("%s当前阶段：%s。", prod_label, stage_cn)
                end
            else
                if cand.stage_label and cand.stage_label ~= "" then stage_cn = cand.stage_label end
                if ascii_ratio(title) > 0.35 then
                    title = prod_label .. "：" .. stage_cn
                end
                if ascii_ratio(summary) > 0.35 then
                    summary = string.format("%s当前阶段：%s（LLM 翻译暂时不可用，请点击原链查看官方英文详情）。", prod_label, stage_cn)
                end
            end
        elseif not cand.localized then
            if ascii_ratio(title) > 0.35 then
                title = prod_label .. " · " .. M.kind_label(kind)
            end
            if ascii_ratio(summary) > 0.35 then
                summary = string.format("检测到 %s 官方发布%s公告（LLM 翻译暂时不可用，请点击原链核对英文全文）。", prod_label, M.kind_label(kind))
            end
        end

        return {
            is_relevant = (cand.preverified_structured == true) and (prod ~= nil),
            confidence = cand.preverified_structured and 0.9 or 0.0,
            product = prod,
            event_kind = kind,
            is_major = is_major,
            title = common.clip(common.convert_utc_text_to_cst(title), 60),
            scope = scope,
            objective_summary = common.clip(common.convert_utc_text_to_cst(summary), 200),
            persona_comment = "",
        }
    end

    -- 按配置控制可见字数（状态过程默认放宽），最后再将零宽水印附加到首行末尾（不占可见字数预算）
    function M.format_alert(ev, style)
        style = common.norm_style(style, "both")
        local effective = style
        if style == "major_persona" then
            effective = (ev.is_major == true) and "both" or "objective"
        end

        local is_status = (ev.event_kind == "status_incident" or ev.event_kind == "status_resolved")
        local max_total = math.max(120, common.cfg_num("max_msg_chars", 450))
        if is_status then
            local status_cap = common.cfg_num("status_max_msg_chars", 0)
            if status_cap > 0 then
                max_total = math.max(200, status_cap)
            else
                max_total = 2400
            end
        end

        local prod_label = common.PRODUCT_LABELS[ev.product] or tostring(ev.product or "AI 服务")
        local kind_label = M.kind_label(ev.event_kind)
        if ev.event_kind == "status_incident" then
            local st_part = common.trim(ev.stage_label or "")
            local imp_part = common.trim(ev.impact or "")
            if st_part ~= "" and imp_part ~= "" then
                kind_label = st_part .. " · " .. imp_part
            elseif st_part ~= "" then
                kind_label = st_part .. "（" .. kind_label .. "）"
            elseif imp_part ~= "" then
                kind_label = kind_label .. " · " .. imp_part
            end
        elseif ev.event_kind == "status_resolved" and ev.impact and ev.impact ~= "" then
            kind_label = kind_label .. "（曾为 " .. ev.impact .. "）"
        end
        local icon = "🔔"
        if ev.event_kind == "status_incident" then icon = "🚨"
        elseif ev.event_kind == "status_resolved" then icon = "✅"
        elseif ev.event_kind == "banked_reset" then icon = "🎟️"
        elseif ev.event_kind == "direct_reset" then icon = "🎉"
        elseif ev.event_kind == "scheduled_reset" then icon = "⏳"
        end

        local time_str = (ev.announced_ts and ev.announced_ts > 0)
            and common.format_cst(ev.announced_ts)
            or common.format_cst(os.time())

        local tail = { ev.notice_date and ("🕒 公告日期：" .. ev.notice_date)
            or ("🕒 " .. (ev.time_label or "时间") .. "：" .. time_str) }
        if ev.source_name and ev.source_name ~= "" then
            local name = common.clip(ev.source_name, 48)
            if ev.source_home then name = name .. " " .. ev.source_home end
            if ev.source_author and ev.source_author ~= "" then
                name = name .. " · @" .. ev.source_author:gsub("^@", "")
            end
            tail[#tail + 1] = "📡 信源：" .. name
        end
        if ev.source_url and ev.source_url ~= "" and ev.source_url ~= ev.source_home then
            tail[#tail + 1] = "🔗 原链：" .. ev.source_url
        end
        local tail_str = table.concat(tail, "\n")

        if effective == "persona" then
            local header = string.format("%s [%s · %s]", icon, prod_label, kind_label)
            local overhead = common.utf8_len(header) + common.utf8_len(tail_str) + 2
            local body_budget = math.max(40, max_total - overhead)
            local body = common.trim(ev.persona_comment or "")
            if body == "" then
                body = common.trim(ev.objective_summary or ev.title or "")
            end
            body = common.clip(body, body_budget)
            return header .. common.WATERMARK .. "\n" .. body .. "\n" .. tail_str
        end

        -- objective 或 both
        local first_line = string.format("%s 【%s】%s", icon, prod_label, kind_label)
        local head_lines = { first_line }
        if ev.title and ev.title ~= "" then
            head_lines[#head_lines + 1] = "📌 摘要：" .. common.clip(ev.title, 60)
        end
        if ev.scope and ev.scope ~= "" then
            head_lines[#head_lines + 1] = "🎯 范围：" .. common.clip(ev.scope, 50)
        end
        if ev.components_summary and ev.components_summary ~= "" then
            head_lines[#head_lines + 1] = "🧩 组件：" .. common.clip(ev.components_summary, 140)
        end

        local persona_block = ""
        if effective == "both" then
            local p = common.trim(ev.persona_comment or "")
            if p ~= "" then
                persona_block = "\n\n💬 " .. common.clip(p, 110)
            end
        end

        local head_str = table.concat(head_lines, "\n")
        local detail_raw = common.trim(ev.objective_summary or "")

        -- 先为原帖与署名留出完整空间，再按预算裁剪正文、人格评论。
        local budget = math.max(20, max_total - common.utf8_len(tail_str) - 2)
        local head = common.clip(head_str, math.max(common.utf8_len(first_line), budget - 32))
        local remaining = budget - common.utf8_len(head)
        if detail_raw ~= "" and remaining > 8 then
            head = head .. "\n📝 详情：" .. common.clip(detail_raw, remaining - 6)
        end
        if common.utf8_len(head .. persona_block) > budget then persona_block = "" end
        local rendered = head .. "\n" .. tail_str .. persona_block

        -- 水印始终附着在首行末尾，绝不参与 clip 裁剪
        local nl = rendered:find("\n", 1, true)
        if nl then
            return rendered:sub(1, nl - 1) .. common.WATERMARK .. rendered:sub(nl)
        end
        return rendered .. common.WATERMARK
    end

    return M
end
