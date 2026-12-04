-- forges.lua — 多代码托管平台 URL 解析、API 请求构造与元数据/Issue/PR/目录/代码响应解析

return function(jn, common)
    local M = {}

    local function trim(s)
        return tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")
    end

    local function split_slash(path)
        local parts = {}
        for p in tostring(path or ""):gmatch("[^/]+") do
            parts[#parts + 1] = p
        end
        return parts
    end

    local function url_encode(str)
        return (tostring(str or ""):gsub("([^%w%-_%.~])", function(c)
            return string.format("%%%02X", string.byte(c))
        end))
    end

    local function host_list(key, defaults)
        local v = jn.config.get(key)
        local out, seen = {}, {}
        local function add(item)
            local h = trim(item):lower():gsub("^https?://", ""):gsub("/.*$", "")
            if h ~= "" and not seen[h] then
                seen[h] = true
                out[h] = true
            end
        end
        if type(v) == "table" and #v > 0 then
            for _, item in ipairs(v) do add(item) end
        elseif type(v) == "string" and v ~= "" then
            for item in (v .. ","):gmatch("([^,]*),") do add(item) end
        else
            for _, item in ipairs(defaults or {}) do add(item) end
        end
        return out
    end

    local function gitea_whitelist_entries()
        local v = jn.config.get("gitea_whitelist")
        if type(v) ~= "table" then return {} end
        local out = {}
        for _, item in ipairs(v) do
            local s = trim(item):lower():gsub("^https?://", ""):gsub("/+$", "")
            if s ~= "" then out[#out + 1] = s end
        end
        return out
    end

    local function gitea_allowed(host, owner, repo, subtype, wl)
        if not wl or #wl == 0 then return true end
        local o_r = (owner .. "/" .. repo):lower()
        local full = (host .. "/" .. o_r):lower()
        local o_wild = (owner .. "/*"):lower()
        local h_o_wild = (host .. "/" .. owner .. "/*"):lower()
        local h_wild = (host .. "/*"):lower()
        for _, rule in ipairs(wl) do
            local target, sub_filter = rule:match("^([^:]+):([%w_]+)$")
            if not target then target, sub_filter = rule, nil end
            local sub_ok = (sub_filter == nil) or (sub_filter == subtype)
                or (subtype == "src_ambiguous" and (sub_filter == "tree" or sub_filter == "blob"))
            if sub_ok and (target == full or target == o_r or target == h_o_wild or target == o_wild or target == h_wild or target == host) then
                return true
            end
        end
        return false
    end

    local RESERVED = {
        explore = true, trending = true, topics = true, settings = true, organizations = true,
        enterprises = true, login = true, signup = true, register = true, search = true,
        marketplace = true, sponsors = true, notifications = true, pulls = true, issues = true,
        features = true, enterprise = true, about = true, pricing = true, blog = true,
        security = true, collections = true, events = true, apps = true, users = true,
        orgs = true, assets = true, avatars = true, attachments = true,
        dashboard = true, admin = true, help = true, projects = true, groups = true, api = true,
    }

    local function parse_line_frag(frag)
        if not frag or frag == "" then return nil, nil end
        local s, e = frag:match("^L(%d+)%-L?(%d+)$")
        if s then return tonumber(s), tonumber(e) end
        s = frag:match("^L(%d+)$")
        if s then return tonumber(s), tonumber(s) end
        return nil, nil
    end

    local function normalize_avatar(host, url)
        local u = trim(url)
        if u == "" then return "" end
        if u:sub(1, 1) == "/" then
            return "https://" .. host .. u
        end
        return u
    end

    local function platform_display(kind, host)
        if kind == "github" then return "github", "GitHub" end
        if kind == "gitee" then return "gitee", "Gitee" end
        if kind == "gitcode" then return "gitcode", "GitCode" end
        if kind == "atomgit" then return "atomgit", "AtomGit" end
        if kind == "gitlab" then
            if host == "gitlab.com" then return "gitlab", "GitLab" end
            return "gitlab", "GitLab"
        end
        if kind == "gitea" then
            if host == "codeberg.org" then return "codeberg", "Codeberg" end
            return "gitea", "Gitea"
        end
        return kind, kind
    end

    local function subtype_enabled(subtype)
        if subtype == "issue" then return common.cfg_bool("enable_issue", true) end
        if subtype == "pr" then return common.cfg_bool("enable_pr", true) end
        if subtype == "tree" then return common.cfg_bool("enable_tree", true) end
        if subtype == "blob" then return common.cfg_bool("enable_blob", true) end
        if subtype == "src_ambiguous" then
            return common.cfg_bool("enable_tree", true) or common.cfg_bool("enable_blob", true)
        end
        return true
    end

    local function parse_tail_std(parts, frag, host, is_gitea)
        if #parts == 2 then
            return { subtype = "repo" }
        end
        local sub = parts[3]
        if sub == "issues" and parts[4] and parts[4] ~= "" and parts[4] ~= "new" then
            return { subtype = "issue", item_id = parts[4] }
        end
        if (sub == "pull" or sub == "pulls") and parts[4] and parts[4]:match("^%d+$") then
            return { subtype = "pr", item_id = parts[4] }
        end
        if sub == "tree" and parts[4] and parts[4] ~= "" then
            local rest = {}
            for i = 5, #parts do rest[#rest + 1] = parts[i] end
            return { subtype = "tree", ref = parts[4], subpath = table.concat(rest, "/") }
        end
        if sub == "blob" and parts[4] and parts[5] then
            local rest = {}
            for i = 5, #parts do rest[#rest + 1] = parts[i] end
            local ls, le = parse_line_frag(frag)
            return { subtype = "blob", ref = parts[4], subpath = table.concat(rest, "/"), line_start = ls, line_end = le }
        end
        if is_gitea and sub == "src" and (parts[4] == "branch" or parts[4] == "tag" or parts[4] == "commit") and parts[5] then
            local rest = {}
            for i = 6, #parts do rest[#rest + 1] = parts[i] end
            local ls, le = parse_line_frag(frag)
            local sp = table.concat(rest, "/")
            if ls or sp:match("%.[%w%-_]+$") then
                return { subtype = (sp == "" and "tree" or "src_ambiguous"), ref = parts[5], subpath = sp, line_start = ls, line_end = le }
            end
            return { subtype = (sp == "" and "tree" or "src_ambiguous"), ref = parts[5], subpath = sp }
        end
        return nil
    end

    local function parse_gitlab_path(path_no_q, frag)
        local left, right = path_no_q:match("^(.-)/%-/(.+)$")
        if not left then
            left = path_no_q:gsub("/+$", "")
            right = ""
        end
        local lparts = split_slash(left)
        if #lparts < 2 then return nil end
        if RESERVED[lparts[1]:lower()] then return nil end
        local repo = lparts[#lparts]:gsub("%.git$", "")
        local owner_parts = {}
        for i = 1, #lparts - 1 do owner_parts[#owner_parts + 1] = lparts[i] end
        local owner = table.concat(owner_parts, "/")
        if owner == "" or repo == "" then return nil end

        local meta = { subtype = "repo" }
        if right ~= "" then
            local rparts = split_slash(right)
            if rparts[1] == "issues" and rparts[2] and rparts[2]:match("^%d+$") then
                meta = { subtype = "issue", item_id = rparts[2] }
            elseif rparts[1] == "merge_requests" and rparts[2] and rparts[2]:match("^%d+$") then
                meta = { subtype = "pr", item_id = rparts[2] }
            elseif rparts[1] == "tree" and rparts[2] then
                local rest = {}
                for i = 3, #rparts do rest[#rest + 1] = rparts[i] end
                meta = { subtype = "tree", ref = rparts[2], subpath = table.concat(rest, "/") }
            elseif rparts[1] == "blob" and rparts[2] and rparts[3] then
                local rest = {}
                for i = 3, #rparts do rest[#rest + 1] = rparts[i] end
                local ls, le = parse_line_frag(frag)
                meta = { subtype = "blob", ref = rparts[2], subpath = table.concat(rest, "/"), line_start = ls, line_end = le }
            else
                return nil
            end
        end
        return owner, repo, meta
    end

    function M.parse_urls(raw)
        if not raw or raw == "" then return {} end
        local enable_gh = common.cfg_bool("enable_github", true)
        local enable_gitee = common.cfg_bool("enable_gitee", true)
        local enable_gc = common.cfg_bool("enable_gitcode", true)
        local enable_ag = common.cfg_bool("enable_atomgit", true)
        local gitlab_hosts = host_list("gitlab_hosts", { "gitlab.com" })
        local gitea_hosts = host_list("gitea_hosts", { "codeberg.org" })
        local gitea_wl = gitea_whitelist_entries()

        local seen, entries = {}, {}
        for full_url in raw:gmatch("https?://[^%s\"'<>%]%)]+") do
            local clean = full_url:gsub("[,%.;:!?]+$", "")
            local scheme, host, tail = clean:match("^(https?)://([^/]+)(.*)$")
            if host then
                local hlow = host:lower()
                local kind
                if hlow == "github.com" and enable_gh then
                    kind = "github"
                elseif hlow == "gitee.com" and enable_gitee then
                    kind = "gitee"
                elseif hlow == "gitcode.com" and enable_gc then
                    kind = "gitcode"
                elseif hlow == "atomgit.com" and enable_ag then
                    kind = "atomgit"
                elseif gitlab_hosts[hlow] then
                    kind = "gitlab"
                elseif gitea_hosts[hlow] then
                    kind = "gitea"
                end

                if kind and tail and tail ~= "" and tail ~= "/" then
                    local path_q, frag = tail:match("^([^#]*)#?(.*)$")
                    local path_no_q = (path_q or ""):match("^([^?]*)") or ""
                    local owner, repo, subinfo

                    if kind == "gitlab" then
                        owner, repo, subinfo = parse_gitlab_path(path_no_q, frag)
                    else
                        local parts = split_slash(path_no_q)
                        if #parts >= 2 and not RESERVED[parts[1]:lower()] then
                            owner = parts[1]
                            repo = parts[2]:gsub("%.git$", "")
                            if owner ~= "" and repo ~= "" then
                                subinfo = parse_tail_std(parts, frag, hlow, kind == "gitea")
                            end
                        end
                    end

                    if owner and repo and subinfo and subtype_enabled(subinfo.subtype) then
                        local ok = true
                        if kind == "gitea" then
                            ok = gitea_allowed(hlow, owner, repo, subinfo.subtype, gitea_wl)
                        end
                        if ok then
                            local key_id = subinfo.subtype .. ":" .. tostring(subinfo.item_id or subinfo.subpath or "")
                            if subinfo.ref then key_id = key_id .. "@" .. subinfo.ref end
                            if subinfo.line_start then
                                key_id = key_id .. "#L" .. tostring(subinfo.line_start) .. "-" .. tostring(subinfo.line_end or subinfo.line_start)
                            end
                            local key = kind .. ":" .. hlow .. "/" .. owner:lower() .. "/" .. repo:lower() .. "#" .. key_id
                            if not seen[key] then
                                seen[key] = true
                                local pkey, plabel = platform_display(kind, hlow)
                                entries[#entries + 1] = {
                                    kind = kind,
                                    platform_key = pkey,
                                    platform_label = plabel,
                                    host = hlow,
                                    owner = owner,
                                    repo = repo,
                                    subtype = subinfo.subtype,
                                    item_id = subinfo.item_id,
                                    ref = subinfo.ref,
                                    subpath = subinfo.subpath,
                                    line_start = subinfo.line_start,
                                    line_end = subinfo.line_end,
                                    key = key,
                                    url = clean,
                                }
                            end
                        end
                    end
                end
            end
        end
        return entries
    end

    function M.headers_for(kind)
        local h = { ["User-Agent"] = "JuanNiang-Neo-repo-intro/2.0" }
        if kind == "github" then
            h["Accept"] = "application/vnd.github+json"
            local tok = common.cfg_string("github_token", "")
            if tok ~= "" then h["Authorization"] = "Bearer " .. tok end
        elseif kind == "gitee" then
            local tok = common.cfg_string("gitee_token", "")
            if tok ~= "" then h["Authorization"] = "Bearer " .. tok end
        elseif kind == "gitcode" then
            local tok = common.cfg_string("gitcode_token", "")
            if tok ~= "" then h["Authorization"] = "Bearer " .. tok end
        elseif kind == "atomgit" then
            local tok = common.cfg_string("atomgit_token", "")
            if tok ~= "" then h["Authorization"] = "Bearer " .. tok end
        elseif kind == "gitlab" then
            local tok = common.cfg_string("gitlab_token", "")
            if tok ~= "" then h["PRIVATE-TOKEN"] = tok end
        elseif kind == "gitea" then
            local tok = common.cfg_string("gitea_token", "")
            if tok ~= "" then h["Authorization"] = "token " .. tok end
        end
        return h
    end

    local function api_base(e)
        if e.kind == "github" then return "https://api.github.com"
        elseif e.kind == "gitee" then return "https://gitee.com/api/v5"
        elseif e.kind == "gitcode" then return "https://api.gitcode.com/api/v5"
        elseif e.kind == "atomgit" then return "https://api.atomgit.com/api/v5"
        elseif e.kind == "gitlab" then return "https://" .. e.host .. "/api/v4"
        elseif e.kind == "gitea" then return "https://" .. e.host .. "/api/v1"
        end
        return ""
    end

    function M.build_requests(e)
        local base = api_base(e)
        local full_slug = e.owner .. "/" .. e.repo
        local pid = url_encode(full_slug)
        local reqs = {}

        if e.kind == "gitlab" then
            reqs[#reqs + 1] = { stage = "meta", url = base .. "/projects/" .. pid }
            reqs[#reqs + 1] = { stage = "langs", url = base .. "/projects/" .. pid .. "/languages" }
        else
            reqs[#reqs + 1] = { stage = "meta", url = base .. "/repos/" .. full_slug }
        end

        if e.subtype == "repo" then
            if e.kind == "gitlab" then
                reqs[#reqs + 1] = { stage = "readme", url = base .. "/projects/" .. pid .. "/repository/files/README.md/raw?ref=HEAD" }
            elseif e.kind == "gitea" then
                reqs[#reqs + 1] = { stage = "readme", url = base .. "/repos/" .. full_slug .. "/contents/README.md" }
            else
                reqs[#reqs + 1] = { stage = "readme", url = base .. "/repos/" .. full_slug .. "/readme" }
            end
        elseif e.subtype == "issue" then
            if e.kind == "gitlab" then
                reqs[#reqs + 1] = { stage = "issue", url = base .. "/projects/" .. pid .. "/issues/" .. e.item_id }
                reqs[#reqs + 1] = { stage = "comments", url = base .. "/projects/" .. pid .. "/issues/" .. e.item_id .. "/notes?per_page=10" }
            else
                reqs[#reqs + 1] = { stage = "issue", url = base .. "/repos/" .. full_slug .. "/issues/" .. e.item_id }
                reqs[#reqs + 1] = { stage = "comments", url = base .. "/repos/" .. full_slug .. "/issues/" .. e.item_id .. "/comments?per_page=10" }
            end
        elseif e.subtype == "pr" then
            if e.kind == "gitlab" then
                reqs[#reqs + 1] = { stage = "pr", url = base .. "/projects/" .. pid .. "/merge_requests/" .. e.item_id }
                reqs[#reqs + 1] = { stage = "pr_files", url = base .. "/projects/" .. pid .. "/merge_requests/" .. e.item_id .. "/changes" }
            else
                reqs[#reqs + 1] = { stage = "pr", url = base .. "/repos/" .. full_slug .. "/pulls/" .. e.item_id }
                reqs[#reqs + 1] = { stage = "pr_files", url = base .. "/repos/" .. full_slug .. "/pulls/" .. e.item_id .. "/files?per_page=30" }
            end
        elseif e.subtype == "tree" or e.subtype == "src_ambiguous" then
            local p = url_encode(e.subpath or "")
            local ref = url_encode(e.ref or "HEAD")
            if e.kind == "gitlab" then
                reqs[#reqs + 1] = { stage = "tree", url = base .. "/projects/" .. pid .. "/repository/tree?path=" .. p .. "&ref=" .. ref .. "&per_page=80" }
            else
                local path_seg = (e.subpath and e.subpath ~= "") and ("/" .. e.subpath) or ""
                reqs[#reqs + 1] = { stage = "contents", url = base .. "/repos/" .. full_slug .. "/contents" .. path_seg .. "?ref=" .. ref }
            end
        elseif e.subtype == "blob" then
            local ref = url_encode(e.ref or "HEAD")
            if e.kind == "gitlab" then
                reqs[#reqs + 1] = { stage = "blob_raw", url = base .. "/projects/" .. pid .. "/repository/files/" .. url_encode(e.subpath or "") .. "/raw?ref=" .. ref }
            else
                reqs[#reqs + 1] = { stage = "contents", url = base .. "/repos/" .. full_slug .. "/contents/" .. (e.subpath or "") .. "?ref=" .. ref }
            end
        end

        return reqs
    end

    local function extract_content_text(d)
        if type(d) ~= "table" then return "" end
        if d.encoding == "base64" and type(d.content) == "string" then
            return common.b64_decode(d.content) or ""
        end
        if type(d.content) == "string" then return d.content end
        return ""
    end

    local function slice_lines(text, sline, eline)
        if not sline then return tostring(text or "") end
        local src = tostring(text or "")
        local lines, pos = {}, 1
        while pos <= #src + 1 do
            local nl = src:find("\n", pos, true)
            if not nl then
                lines[#lines + 1] = src:sub(pos)
                break
            end
            lines[#lines + 1] = src:sub(pos, nl - 1)
            pos = nl + 1
        end
        if #lines == 0 then return "" end
        local s = math.max(1, sline)
        local e = math.min(#lines, eline or s)
        if s > #lines then
            s, e = 1, #lines
        end
        local out = {}
        for i = s, e do
            out[#out + 1] = string.format("%d: %s", i, lines[i])
        end
        return table.concat(out, "\n")
    end

    function M.apply_response(e, stage, body, err, status)
        if err or status < 200 or status >= 300 or not body or body == "" then
            if stage == "meta" and not e.meta then
                e.meta_err = err or ("HTTP " .. tostring(status))
            elseif (stage == "issue" or stage == "pr") and status >= 400 then
                e.sub_err = "HTTP " .. tostring(status)
            end
            return
        end

        if stage == "readme" then
            local raw = body
            if body:match("^%s*{") then
                local d = jn.json.decode(body)
                if type(d) == "table" then raw = extract_content_text(d) end
            end
            e.readme = common.truncate(raw, common.cfg_num("github_readme_max_chars", common.cfg_num("max_readme_chars", 30000)))
            return
        elseif stage == "blob_raw" then
            local sliced = slice_lines(body, e.line_start, e.line_end)
            e.code_text = common.truncate(sliced, common.cfg_num("max_code_chars", 8000))
            return
        end

        local d = jn.json.decode(body)
        if type(d) ~= "table" then return end

        if stage == "meta" then
            local lic = ""
            if type(d.license) == "table" then lic = d.license.spdx_id or d.license.name or ""
            elseif type(d.license) == "string" then lic = d.license end
            local av = ""
            if e.kind == "gitlab" then
                av = d.avatar_url or (type(d.namespace) == "table" and d.namespace.avatar_url) or ""
            else
                av = (type(d.owner) == "table" and d.owner.avatar_url) or d.avatar_url or ""
            end
            e.meta = {
                name = d.path_with_namespace or d.full_name or (e.owner .. "/" .. e.repo),
                desc = d.description or "",
                stars = d.stargazers_count or d.stars_count or d.star_count or 0,
                forks = d.forks_count or 0,
                issues = d.open_issues_count or 0,
                lang = d.language or (e.meta and e.meta.lang) or "",
                license = (lic ~= "" and lic ~= "NOASSERTION") and lic or "Open Source",
                avatar = normalize_avatar(e.host, av),
            }
        elseif stage == "langs" then
            -- GitLab /languages returns { Go = 82.4, Shell = 17.6 }
            local best_k, best_v = nil, -1
            for k, v in pairs(d) do
                if type(v) == "number" and v > best_v then
                    best_k, best_v = k, v
                end
            end
            if best_k then
                e.meta = e.meta or {}
                e.meta.lang = best_k
            end
        elseif stage == "issue" then
            local author_tbl = d.user or d.author or {}
            local labels = {}
            for _, lb in ipairs(d.labels or {}) do
                if type(lb) == "table" and lb.name then labels[#labels + 1] = tostring(lb.name)
                elseif type(lb) == "string" then labels[#labels + 1] = lb end
            end
            local st = tostring(d.state or "open"):lower()
            e.issue = {
                title = d.title or "",
                body = common.truncate(d.body or d.description or "", 5000),
                state = (st == "opened" or st == "open") and "open" or "closed",
                author = author_tbl.username or author_tbl.login or author_tbl.name or "author",
                avatar = normalize_avatar(e.host, author_tbl.avatar_url or ""),
                comments = tonumber(d.comments or d.user_notes_count or 0) or 0,
                updated_at = tostring(d.updated_at or ""):sub(1, 10),
                labels = labels,
            }
        elseif stage == "comments" then
            local notes = {}
            for i, c in ipairs(d) do
                if i > 6 then break end
                if type(c) == "table" and not c.system then
                    local u = c.user or c.author or {}
                    notes[#notes + 1] = "@" .. (u.username or u.login or "user") .. ": " .. common.truncate(c.body or "", 300)
                end
            end
            e.comments_text = table.concat(notes, "\n")
        elseif stage == "pr" then
            local author_tbl = d.user or d.author or {}
            local st = tostring(d.state or "open"):lower()
            local merged = (d.merged == true) or (st == "merged")
            e.pr = {
                title = d.title or "",
                body = common.truncate(d.body or d.description or "", 5000),
                state = merged and "merged" or ((st == "opened" or st == "open") and "open" or "closed"),
                author = author_tbl.username or author_tbl.login or author_tbl.name or "author",
                avatar = normalize_avatar(e.host, author_tbl.avatar_url or ""),
                additions = tonumber(d.additions or 0) or 0,
                deletions = tonumber(d.deletions or 0) or 0,
                changed_files = tonumber(d.changed_files or d.changes_count or 0) or 0,
                commits = tonumber(d.commits or 0) or 0,
                base_branch = (type(d.base) == "table" and d.base.ref) or d.target_branch or "main",
                head_branch = (type(d.head) == "table" and d.head.ref) or d.source_branch or "feature",
            }
        elseif stage == "pr_files" then
            local list = d.changes or d
            if type(list) == "table" then
                local paths = {}
                for i, f in ipairs(list) do
                    if i <= 15 and type(f) == "table" then
                        paths[#paths + 1] = f.filename or f.new_path or f.old_path or ""
                    end
                end
                e.pr_files = paths
                if e.pr and e.pr.changed_files == 0 then
                    e.pr.changed_files = #list
                end
            end
        elseif stage == "tree" or stage == "contents" then
            -- 判断目录数组还是单文件对象
            if #d > 0 or (stage == "tree") then
                if e.subtype == "src_ambiguous" then e.subtype = "tree" end
                local items = {}
                for i, it in ipairs(d) do
                    if i > 60 then break end
                    if type(it) == "table" and it.name then
                        local tag = (it.type == "dir" or it.type == "tree") and "[DIR]" or "[FILE]"
                        items[#items + 1] = tag .. " " .. tostring(it.name)
                    end
                end
                e.tree_items = table.concat(items, "\n")
            else
                if e.subtype == "src_ambiguous" then e.subtype = "blob" end
                local code = extract_content_text(d)
                local sliced = slice_lines(code, e.line_start, e.line_end)
                e.code_text = common.truncate(sliced, common.cfg_num("max_code_chars", 8000))
            end
        end
    end

    return M
end
