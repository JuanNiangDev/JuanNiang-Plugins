-- card.lua — repo-intro 代码仓库 / Issue / PR 卡片渲染（T2I）、正文组装与发送

return function(jn, common, deps)
    local M = {}

    local card_ctx_batch_tbl = {}

    local PLATFORM_BADGES = {
        github = { color = "#181717", bg = "#f6f8fa", bd = "#d0d7de", text = "#1f2328",
            path = "M12 .297c-6.63 0-12 5.373-12 12 0 5.303 3.438 9.8 8.205 11.385.6.113.82-.258.82-.577 0-.285-.01-1.04-.015-2.04-3.338.724-4.042-1.61-4.042-1.61C4.422 18.07 3.633 17.7 3.633 17.7c-1.087-.744.084-.729.084-.729 1.205.084 1.838 1.236 1.838 1.236 1.07 1.835 2.809 1.305 3.495.998.108-.776.417-1.305.76-1.605-2.665-.3-5.466-1.332-5.466-5.93 0-1.31.465-2.38 1.235-3.22-.135-.303-.54-1.523.105-3.176 0 0 1.005-.322 3.3 1.23.96-.267 1.98-.399 3-.405 1.02.006 2.04.138 3 .405 2.28-1.552 3.285-1.23 3.285-1.23.645 1.653.24 2.873.12 3.176.765.84 1.23 1.91 1.23 3.22 0 4.61-2.805 5.625-5.475 5.92.42.36.81 1.096.81 2.22 0 1.606-.015 2.896-.015 3.286 0 .315.21.69.825.57C20.565 22.092 24 17.592 24 12.297c0-6.627-5.373-12-12-12" },
        atomgit = { color = "#DA203E", bg = "#f8fafc", bd = "#dce3ec", text = "#1e293b",
            path = "m15.585 4.586.486-.274q.032.17.06.303c.032.158.06.289.072.418.103 1.118.665 1.941 1.462 2.127 1.165.27 2.264-.177 2.856-1.164.711-1.184.403-2.634-.808-3.507C16.346.061 12.647-.609 8.663.56.072 3.095-2.867 13.65 3.23 20.122c2.608 2.769 5.92 3.964 9.68 3.873 4.817-.113 8.285-2.513 10.5-6.674 1.57-2.952-.137-6.178-3.405-6.849a21 21 0 0 0-5.675-.362 4.8 4.8 0 0 0-1.805.548c-.625.325-.805.998-.735 1.666.065.608.531.972 1.086 1.064 1.118.175 2.25.277 3.378.37.327.027.657.03.986.033.473.005.944.01 1.405.086 1.314.217 1.766 1.284 1.09 2.425a4.7 4.7 0 0 1-.577.766 6.55 6.55 0 0 1-3.318 1.964c-2.333.57-4.669.603-6.99-.13-2.645-.835-4.221-2.777-4.277-5.392A9.1 9.1 0 0 1 5.76 8.907c.36-.654.558-1.327.503-2.067a26 26 0 0 1-.05-.972l-.025-.565q.401.084.792.212c1.011.406 2.007.592 3.102.294a5.6 5.6 0 0 1 1.902-.122 4.76 4.76 0 0 0 2.921-.714c.218-.128.439-.251.681-.387" },
        gitcode = { color = "#DA203E", bg = "#f8fafc", bd = "#dce3ec", text = "#1e293b",
            path = "m15.585 4.586.486-.274q.032.17.06.303c.032.158.06.289.072.418.103 1.118.665 1.941 1.462 2.127 1.165.27 2.264-.177 2.856-1.164.711-1.184.403-2.634-.808-3.507C16.346.061 12.647-.609 8.663.56.072 3.095-2.867 13.65 3.23 20.122c2.608 2.769 5.92 3.964 9.68 3.873 4.817-.113 8.285-2.513 10.5-6.674 1.57-2.952-.137-6.178-3.405-6.849a21 21 0 0 0-5.675-.362 4.8 4.8 0 0 0-1.805.548c-.625.325-.805.998-.735 1.666.065.608.531.972 1.086 1.064 1.118.175 2.25.277 3.378.37.327.027.657.03.986.033.473.005.944.01 1.405.086 1.314.217 1.766 1.284 1.09 2.425a4.7 4.7 0 0 1-.577.766 6.55 6.55 0 0 1-3.318 1.964c-2.333.57-4.669.603-6.99-.13-2.645-.835-4.221-2.777-4.277-5.392A9.1 9.1 0 0 1 5.76 8.907c.36-.654.558-1.327.503-2.067a26 26 0 0 1-.05-.972l-.025-.565q.401.084.792.212c1.011.406 2.007.592 3.102.294a5.6 5.6 0 0 1 1.902-.122 4.76 4.76 0 0 0 2.921-.714c.218-.128.439-.251.681-.387" },
        gitee = { color = "#C71D23", bg = "#f8fafc", bd = "#dce3ec", text = "#1e293b",
            path = "M11.984 0A12 12 0 0 0 0 12a12 12 0 0 0 12 12 12 12 0 0 0 12-12A12 12 0 0 0 12 0a12 12 0 0 0-.016 0zm6.09 5.333c.328 0 .593.266.592.593v1.482a.594.594 0 0 1-.593.592H9.777c-.982 0-1.778.796-1.778 1.778v5.63c0 .327.266.592.593.592h5.63c.982 0 1.778-.796 1.778-1.778v-.296a.593.593 0 0 0-.592-.593h-4.15a.592.592 0 0 1-.592-.592v-1.482a.593.593 0 0 1 .593-.592h6.815c.327 0 .593.265.593.592v3.408a4 4 0 0 1-4 4H5.926a.593.593 0 0 1-.593-.593V9.778a4.444 4.444 0 0 1 4.445-4.444h8.296Z" },
        gitlab = { color = "#FC6D26", bg = "#f8fafc", bd = "#dce3ec", text = "#1e293b",
            path = "m23.6004 9.5927-.0337-.0862L20.3.9814a.851.851 0 0 0-.3362-.405.8748.8748 0 0 0-.9997.0539.8748.8748 0 0 0-.29.4399l-2.2055 6.748H7.5375l-2.2057-6.748a.8573.8573 0 0 0-.29-.4412.8748.8748 0 0 0-.9997-.0537.8585.8585 0 0 0-.3362.4049L.4332 9.5015l-.0325.0862a6.0657 6.0657 0 0 0 2.0119 7.0105l.0113.0087.03.0213 4.976 3.7264 2.462 1.8633 1.4995 1.1321a1.0085 1.0085 0 0 0 1.2197 0l1.4995-1.1321 2.4619-1.8633 5.006-3.7489.0125-.01a6.0682 6.0682 0 0 0 2.0094-7.003z" },
        gitea = { color = "#609926", bg = "#f8fafc", bd = "#dce3ec", text = "#1e293b",
            path = "M4.209 4.603c-.247 0-.525.02-.84.088-.333.07-1.28.283-2.054 1.027C-.403 7.25.035 9.685.089 10.052c.065.446.263 1.687 1.21 2.768 1.749 2.141 5.513 2.092 5.513 2.092s.462 1.103 1.168 2.119c.955 1.263 1.936 2.248 2.89 2.367 2.406 0 7.212-.004 7.212-.004s.458.004 1.08-.394c.535-.324 1.013-.893 1.013-.893s.492-.527 1.18-1.73c.21-.37.385-.729.538-1.068 0 0 2.107-4.471 2.107-8.823-.042-1.318-.367-1.55-.443-1.627-.156-.156-.366-.153-.366-.153s-4.475.252-6.792.306c-.508.011-1.012.023-1.512.027v4.474l-.634-.301c0-1.39-.004-4.17-.004-4.17-1.107.016-3.405-.084-3.405-.084s-5.399-.27-5.987-.324c-.187-.011-.401-.032-.648-.032zm.354 1.832h.111s.271 2.269.6 3.597C5.549 11.147 6.22 13 6.22 13s-.996-.119-1.641-.348c-.99-.324-1.409-.714-1.409-.714s-.73-.511-1.096-1.52C1.444 8.73 2.021 7.7 2.021 7.7s.32-.859 1.47-1.145c.395-.106.863-.12 1.072-.12zm8.33 2.554c.26.003.509.127.509.127l.868.422-.529 1.075a.686.686 0 0 0-.614.359.685.685 0 0 0 .072.756l-.939 1.924a.69.69 0 0 0-.66.527.687.687 0 0 0 .347.763.686.686 0 0 0 .867-.206.688.688 0 0 0-.069-.882l.916-1.874a.667.667 0 0 0 .237-.02.657.657 0 0 0 .271-.137 8.826 8.826 0 0 1 1.016.512.761.761 0 0 1 .286.282c.073.21-.073.569-.073.569-.087.29-.702 1.55-.702 1.55a.692.692 0 0 0-.676.477.681.681 0 1 0 1.157-.252c.073-.141.141-.282.214-.431.19-.397.515-1.16.515-1.16.035-.066.218-.394.103-.814-.095-.435-.48-.638-.48-.638-.467-.301-1.116-.58-1.116-.58s0-.156-.042-.27a.688.688 0 0 0-.148-.241l.516-1.062 2.89 1.401s.48.218.583.619c.073.282-.019.534-.069.657-.24.587-2.1 4.317-2.1 4.317s-.232.554-.748.588a1.065 1.065 0 0 1-.393-.045l-.202-.08-4.31-2.1s-.417-.218-.49-.596c-.083-.31.104-.691.104-.691l2.073-4.272s.183-.37.466-.497a.855.855 0 0 1 .35-.077z" },
        codeberg = { color = "#2185D0", bg = "#f8fafc", bd = "#dce3ec", text = "#1e293b",
            path = "M11.999.747A11.974 11.974 0 0 0 0 12.75c0 2.254.635 4.465 1.833 6.376L11.837 6.19c.072-.092.251-.092.323 0l4.178 5.402h-2.992l.065.239h3.113l.882 1.138h-3.674l.103.374h3.86l.777 1.003h-4.358l.135.483h4.593l.695.894h-5.038l.165.589h5.326l.609.785h-5.717l.182.65h6.038l.562.727h-6.397l.183.65h6.717A12.003 12.003 0 0 0 24 12.75 11.977 11.977 0 0 0 11.999.747zm3.654 19.104.182.65h5.326c.173-.204.353-.433.513-.65zm.385 1.377.18.65h3.563c.233-.198.485-.428.712-.65zm.383 1.377.182.648h1.203c.356-.204.685-.412 1.042-.648zz" },
    }

    local LANG_COLORS = {
        Go = "#00add8", Python = "#3572a5", TypeScript = "#3178c6", JavaScript = "#f1e05a",
        Rust = "#dea584", ["C++"] = "#f34b7d", C = "#555555", Java = "#b07219",
        Vue = "#41b883", Lua = "#000080", Shell = "#89e051", Kotlin = "#a97bff",
        Swift = "#f05138", Ruby = "#701516", PHP = "#4f5d95", ["C#"] = "#178600",
    }

    local function html_escape(s)
        return (tostring(s or "")
            :gsub("&", "&amp;")
            :gsub("<", "&lt;")
            :gsub(">", "&gt;")
            :gsub('"', "&quot;")
            :gsub("'", "&#39;"))
    end

    local function badge_html(e)
        local key = e.platform_key or e.kind or "github"
        local spec = PLATFORM_BADGES[key] or PLATFORM_BADGES.github
        local label = html_escape(e.platform_label or key)
        return string.format(
            '<span class="official-badge" style="background:%s;border-color:%s;color:%s;"><svg viewBox="0 0 24 24" fill="%s"><path d="%s"/></svg><span>%s</span></span>',
            spec.bg, spec.bd, spec.text, spec.color, spec.path, label
        )
    end

    local function avatar_block(img_url, owner_name, round_circle)
        local initials = tostring(owner_name or "RP"):gsub("[^%w]", ""):sub(1, 2):upper()
        if initials == "" then initials = "RP" end
        local cls = round_circle and "avatar-wrap circle" or "avatar-wrap"
        local style = round_circle and 'style="border-radius:50%;"' or ''
        if img_url and img_url ~= "" then
            return string.format(
                '<div class="%s" %s><span class="avatar-fallback" style="display:none;">%s</span><img src="%s" onerror="this.style.display=\'none\';this.previousElementSibling.style.display=\'flex\';" alt="avatar"></div>',
                cls, style, html_escape(initials), html_escape(img_url)
            )
        end
        return string.format('<div class="%s" %s><span class="avatar-fallback">%s</span></div>', cls, style, html_escape(initials))
    end

    local function load_template_file(name)
        local tpl, err = jn.file.read("templates/" .. name)
        if not tpl then
            jn.log.warn("[repo-intro] 卡片模板读取失败 templates/" .. name .. " err=" .. tostring(err))
            return nil
        end
        return tpl
    end

    local function load_repo_template()
        local raw = common.cfg_string("card_template", "1")
        if raw == "5" then raw = "1"
        elseif raw == "6" or raw == "minimal" then raw = "2"
        elseif raw == "random" then raw = tostring(math.random(1, 2)) end
        if raw ~= "1" and raw ~= "2" then raw = "1" end
        return load_template_file("card-" .. raw .. ".html") or load_template_file("card-1.html")
    end

    local function fmt_count(n)
        n = tonumber(n)
        if not n or n < 0 then return "0" end
        if n >= 1000 then
            local k = n / 1000
            if k >= 10 then return string.format("%.0fk", k) end
            return string.format("%.1fk", k)
        end
        return tostring(n)
    end

    local function fill_slots(tpl, data)
        local out = tpl
        for k, v in pairs(data) do
            out = out:gsub("{{" .. k .. "}}", function() return tostring(v) end)
        end
        return out
    end

    local function render_card_html(e)
        local m = e.meta or {}
        local llm = e.llm or {}
        if e.subtype == "issue" and e.issue then
            local tpl = load_template_file("issue.html")
            if not tpl then return nil end
            local iss = e.issue
            local labels_parts = {}
            for i, lb in ipairs(iss.labels or {}) do
                if i > 4 then break end
                local is_bug = tostring(lb):lower():find("bug", 1, true) ~= nil
                labels_parts[#labels_parts + 1] = string.format('<span class="%s">%s</span>',
                    is_bug and "label-chip bug" or "label-chip", html_escape(lb))
            end
            return fill_slots(tpl, {
                STATE_BG = iss.state == "open" and "#1a7f37" or "#8250df",
                STATE_TEXT = iss.state == "open" and "Open" or "Closed",
                OWNER = html_escape(e.owner),
                REPO = html_escape(e.repo),
                ITEM_ID = html_escape("#" .. tostring(e.item_id or "")),
                PLATFORM_BADGE = badge_html(e),
                TITLE = html_escape((llm.title and llm.title ~= "" and llm.title) or iss.title),
                DESC = html_escape((llm.summary and llm.summary ~= "" and llm.summary) or (iss.body ~= "" and iss.body) or (m.desc or "")),
                AVATAR_BLOCK = avatar_block(iss.avatar ~= "" and iss.avatar or m.avatar, iss.author, true),
                AUTHOR = html_escape(iss.author or "user"),
                COMMENTS = fmt_count(iss.comments),
                UPDATED_AT = html_escape(iss.updated_at ~= "" and iss.updated_at or "recent"),
                LABELS_HTML = table.concat(labels_parts),
            })
        elseif e.subtype == "pr" and e.pr then
            local tpl = load_template_file("pr.html")
            if not tpl then return nil end
            local pr = e.pr
            local tot = pr.additions + pr.deletions
            local add_pct = tot > 0 and math.floor((pr.additions / tot) * 100 + 0.5) or 50
            local st_bg = (pr.state == "merged" and "#7c3aed") or (pr.state == "open" and "#1a7f37") or "#cf222e"
            local st_txt = (pr.state == "merged" and "Merged") or (pr.state == "open" and "Open") or "Closed"
            local prefix = (e.kind == "gitlab") and "!" or "#"
            return fill_slots(tpl, {
                STATE_BG = st_bg,
                STATE_TEXT = st_txt,
                OWNER = html_escape(e.owner),
                REPO = html_escape(e.repo),
                ITEM_ID = html_escape(prefix .. tostring(e.item_id or "")),
                PLATFORM_BADGE = badge_html(e),
                TITLE = html_escape((llm.title and llm.title ~= "" and llm.title) or pr.title),
                DESC = html_escape((llm.summary and llm.summary ~= "" and llm.summary) or (pr.body ~= "" and pr.body) or (m.desc or "")),
                AVATAR_BLOCK = avatar_block(pr.avatar ~= "" and pr.avatar or m.avatar, pr.author, true),
                AUTHOR = html_escape(pr.author or "user"),
                ADDITIONS = fmt_count(pr.additions),
                DELETIONS = fmt_count(pr.deletions),
                ADD_PCT = tostring(add_pct),
                CHANGED_FILES = fmt_count(pr.changed_files),
                COMMITS = fmt_count(pr.commits),
                BASE_BRANCH = html_escape(pr.base_branch or "main"),
                HEAD_BRANCH = html_escape(pr.head_branch or "feature"),
            })
        end

        -- 仓库主页 / 目录(tree) / 代码(blob) 均使用仓库卡片模板
        local tpl = load_repo_template()
        if not tpl then return nil end
        local lang = (m.lang and m.lang ~= "") and m.lang or "Other"
        local desc = (llm.desc_cn and llm.desc_cn ~= "" and llm.desc_cn)
            or (llm.desc and llm.desc ~= "" and llm.desc)
            or (llm.summary and llm.summary ~= "" and llm.summary)
            or (m.desc or "")
        local url_display = tostring(e.host or "") .. "/" .. tostring(e.owner) .. "/" .. tostring(e.repo)
        if e.subpath and e.subpath ~= "" then
            url_display = url_display .. "/" .. e.subpath
        end
        return fill_slots(tpl, {
            LICENSE = html_escape((m.license and m.license ~= "" and m.license) or "Open Source"),
            URL_DISPLAY = html_escape(url_display),
            PLATFORM_BADGE = badge_html(e),
            OWNER = html_escape(e.owner),
            REPO = html_escape(e.repo),
            DESC = html_escape(desc),
            AVATAR_BLOCK = avatar_block(m.avatar, e.owner, false),
            STARS = fmt_count(m.stars),
            FORKS = fmt_count(m.forks),
            ISSUES = fmt_count(m.issues),
            LANG_COLOR = LANG_COLORS[lang] or "#64748b",
            LANG_NAME = html_escape(lang),
        })
    end

    local function compose_section(e)
        local lines = {}
        local name = (e.meta and e.meta.name) or (e.owner .. "/" .. e.repo)
        local wm = common.has_valid_llm(e) and common.WATERMARK or ""
        local head_icon = "📦 "
        if e.subtype == "issue" then
            head_icon = "💬 "
            name = name .. " #" .. tostring(e.item_id or "")
        elseif e.subtype == "pr" then
            head_icon = "🔀 "
            name = name .. (e.kind == "gitlab" and " !" or " #") .. tostring(e.item_id or "")
        elseif e.subtype == "tree" then
            head_icon = "📁 "
            name = name .. (e.subpath and e.subpath ~= "" and ("/" .. e.subpath) or "")
        elseif e.subtype == "blob" then
            head_icon = "📄 "
            name = name .. "/" .. tostring(e.subpath or "")
        end
        lines[#lines + 1] = head_icon .. name .. wm

        local llm = e.llm
        local desc_line
        if llm and llm.desc_cn and llm.desc_cn ~= "" then
            desc_line = llm.desc_cn
        elseif llm and llm.title and llm.title ~= "" then
            desc_line = llm.title
        elseif e.issue and e.issue.title ~= "" then
            desc_line = e.issue.title
        elseif e.pr and e.pr.title ~= "" then
            desc_line = e.pr.title
        elseif e.meta and e.meta.desc ~= "" then
            desc_line = e.meta.desc
        end
        if desc_line and desc_line ~= "" then
            lines[#lines + 1] = "📝 " .. desc_line
        end
        local summary = (llm and llm.summary) or ""
        if summary ~= "" then
            lines[#lines + 1] = summary
        end
        local url = e.url or ""
        if url ~= "" then
            lines[#lines + 1] = url
        end
        return table.concat(lines, "\n")
    end

    -- T2I 默认保留 24 小时。为延迟转发预留 6 小时，另留 1 小时余量。
    local CARD_TTL = 17 * 3600
    local function card_key(e)
        return "intro:card:v1:" .. e.key
    end

    local function compose_segments(batch)
        local segs, persisted = {}, {}
        local send_card = common.cfg_bool("card_enabled", true)
        local first = true
        for _, e in ipairs(batch.entries) do
            if not e.skipped and (e.llm or not e.err) then
                local view = e._group_view or e
                local text = compose_section(view)
                if not first then text = "\n\n" .. text end
                first = false
                segs[#segs + 1] = { type = "text", data = { text = text } }
                local entry_imgs = {}
                if e.subtype == "repo" then
                    -- 下载失败时只重发新卡片，避免同批失效的 README 附图再次阻塞。
                    local imgs = not batch.card_retry and (e.key_images or deps.collect_readme_images(e)) or {}
                    for _, img in ipairs(imgs) do
                        segs[#segs + 1] = { type = "image", data = { file = img } }
                        entry_imgs[#entry_imgs + 1] = img
                    end
                end
                if send_card and e.card_url and e.card_url ~= "" then
                    segs[#segs + 1] = { type = "image", data = { file = e.card_url } }
                    entry_imgs[#entry_imgs + 1] = e.card_url
                end
                if e.subtype == "repo" and common.has_valid_llm(view) then
                    persisted[#persisted + 1] = {
                        entry = view,
                        text = compose_section(view),
                        images = entry_imgs,
                    }
                end
            end
        end
        if #segs == 0 then return nil, nil end
        return segs, persisted
    end

    local function send_with_text_fallback(batch, segments)
        local t = batch.target
        local text_segs, has_img = {}, false
        for _, seg in ipairs(segments) do
            if type(seg) == "table" and seg.type == "image" then
                has_img = true
            else
                text_segs[#text_segs + 1] = seg
            end
        end
        if has_img then
            local sync_fn = (t.message_type == "group") and jn.onebot11.send_group_msg_sync
                or jn.onebot11.send_private_msg_sync
            if sync_fn then
                local ok, serr = sync_fn(t.target_id, segments)
                if ok then return "sent" end
                local s = tostring(serr or ""):lower()
                if s:find("timeout", 1, true) or s:find("deadline exceeded", 1, true) then
                    jn.log.warn("[repo-intro] 图文发送响应超时，跳过纯文本降级防双发: " .. tostring(serr))
                    return "unconfirmed"
                end
                if s:find("http download failed: 404", 1, true) then
                    local has_card = false
                    for _, e in ipairs(batch.entries) do
                        if e.card_url and e.card_url ~= "" then
                            has_card = true
                            jn.cache.del(card_key(e))
                            e.card_url = nil
                        end
                    end
                    if has_card and not batch.card_retry then return "refresh" end
                end
                jn.log.warn("[repo-intro] 封面/图片发送失败，直接发送纯文本总结（不补发图片）: " .. tostring(serr))
                segments = text_segs
            end
        end
        if t.message_type == "group" then
            jn.onebot11.send_group_msg(t.target_id, segments)
        else
            jn.onebot11.send_private_msg(t.target_id, segments)
        end
        return segments == text_segs and "text" or "sent"
    end

    local function compose_and_send(batch)
        local segments, persisted = compose_segments(batch)
        if segments then
            local t = batch.target
            if t.reply_quote and t.message_id ~= nil and tostring(t.message_id) ~= "" then
                table.insert(segments, 1, { type = "reply", data = { id = tostring(t.message_id) } })
            end
            local status = send_with_text_fallback(batch, segments)
            if status == "refresh" then
                batch.card_retry = true
                jn.log.warn("[repo-intro] 图片下载返回 404，重新渲染卡片后重试一次")
                return M.start_cards(batch)
            end
            if status ~= "unconfirmed" and persisted and deps.persist_repo_history then
                local gid = (t.message_type == "group") and (tonumber(t.target_id) or 0) or 0
                for _, item in ipairs(persisted) do
                    pcall(deps.persist_repo_history, gid, item.entry, item.text, status == "text" and {} or item.images)
                end
            end
        end
        for _, e in ipairs(batch.entries) do
            if e.owned_dedup then jn.cache.del("dedup:" .. e.key) end
        end
    end

    local function finish_cards(batch)
        for idx, ct in pairs(batch.pending_content or {}) do
            local e = batch.llm_usable and batch.llm_usable[idx]
            if e and common.has_valid_llm(e) then
                if not e._group_sanitized and deps.repo_cache_set then
                    deps.repo_cache_set(e, ct)
                end
            end
        end
        batch.pending_content = nil
        compose_and_send(batch)
    end

    function M.start_cards(batch)
        -- LLM 列表只含本次新请求。渲染需覆盖同一条消息里的缓存命中项。
        local usable = batch.entries
        local is_group = batch.target and batch.target.message_type == "group"
        if is_group and not batch.card_retry then
            for _, e in ipairs(usable) do
                local view, changed = common.sanitize_entry_for_group(e)
                if changed then
                    e._group_view = view
                    e._group_sanitized = true
                end
            end
        end
        local enabled = common.cfg_bool("card_enabled", true)
            and jn.t2i ~= nil and jn.t2i.is_active() and jn.t2i.generate_url_async ~= nil
        if not enabled then
            finish_cards(batch)
            return
        end
        local pending = 0
        for idx, e in ipairs(usable) do
            if e.from_cache and not e._group_sanitized and not batch.card_retry then
                local cached = jn.cache.get(card_key(e))
                e.card_url = cached and cached.url
            end
            if not e.skipped and not e.err and not e.card_url then
                local html = render_card_html(e._group_view or e)
                if html and html ~= "" then
                    pending = pending + 1
                    local rid = jn.t2i.generate_url_async(html, {
                        viewport_width = common.cfg_num("card_width", 900),
                        viewport_height = common.cfg_num("card_height", 450),
                        full_page = true,
                    }, { idx = idx })
                    if not rid or rid == 0 then
                        pending = pending - 1
                        e.card_url = nil
                    else
                        card_ctx_batch_tbl[rid] = batch
                    end
                end
            end
        end
        batch.card_pending = pending
        if pending == 0 then
            finish_cards(batch)
        end
    end

    function M.on_t2i_response(req_id, ctx, result, err)
        local batch = card_ctx_batch_tbl[req_id]
        card_ctx_batch_tbl[req_id] = nil
        if not batch then return end
        local idx = ctx and ctx.idx
        local e = idx and batch.entries[idx]
        if err or not result or result == "" then
            jn.log.warn("[repo-intro] 卡片渲染失败 idx=" .. tostring(idx) .. " err=" .. tostring(err))
            if e then e.card_url = nil end
        else
            e.card_url = result
            if not e._group_sanitized and common.has_valid_llm(e) then
                jn.cache.set(card_key(e), {url = result}, CARD_TTL)
            end
        end
        batch.card_pending = (batch.card_pending or 1) - 1
        if batch.card_pending <= 0 then
            finish_cards(batch)
        end
    end

    return M
end
