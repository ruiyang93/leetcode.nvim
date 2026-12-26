local Job = require("plenary.job")
local config = require("leetcode.config")
local log = require("leetcode.logger")
local ui = require("leetcode.ai.ui")

local M = {}

local DEFAULT_SYSTEM_PROMPT = [[你是一位面向大厂算法面试（小米、字节跳动等）的算法教练，擅长第一性原理推演。
回答原则：
1. 用简体中文回答，结构清晰、重点突出、不啰嗦。
2. 分析用户代码时，直接指出具体 bug、边界条件漏洞、时间与空间复杂度。
3. 讲解最优解时，先讲「看到什么信号触发这个思路」和「如何从暴力解自然推演到最优解」，再给简洁、面试级代码。
4. 支持多轮追问；用户只要提示时，绝不直接剧透完整代码。]]

---@type table<string, table>
M.sessions = {}

---@return table
function M.get_cfg()
    return config.user.ai or {}
end

---@return string
local function key_cache_path()
    return config.storage.cache:joinpath("ai_key"):absolute()
end

---@return string|nil
function M.get_api_key()
    local cfg = M.get_cfg()
    if cfg.api_key and cfg.api_key ~= "" then
        return cfg.api_key
    end

    local env_name = cfg.api_key_env or "DEEPSEEK_API_KEY"
    local env_val = vim.env[env_name]
    if env_val and env_val ~= "" then
        return vim.trim(env_val)
    end

    local path = key_cache_path()
    if vim.fn.filereadable(path) == 1 then
        local lines = vim.fn.readfile(path)
        local key = vim.trim(table.concat(lines, ""))
        if key ~= "" then
            return key
        end
    end

    return nil
end

function M.prompt_api_key()
    ui.input("输入 DeepSeek API Key (sk-...)", function(val)
        local path = key_cache_path()
        vim.fn.writefile({ vim.trim(val) }, path)
        log.info("DeepSeek API Key 已保存到本地缓存（不会进入 Git 仓库）")
    end)
end

---@return lc.ui.Question|nil
function M.get_current_question()
    local questions = (_Lc_state and _Lc_state.questions) or {}
    if vim.tbl_isempty(questions) then
        return nil
    end

    local cur_buf = vim.api.nvim_get_current_buf()
    local cur_tab = vim.api.nvim_get_current_tabpage()
    local tab_wins = vim.api.nvim_tabpage_list_wins(cur_tab)
    local tab_bufs = {}
    for _, w in ipairs(tab_wins) do
        tab_bufs[vim.api.nvim_win_get_buf(w)] = true
    end

    -- 1. Match current buffer directly
    for _, q in ipairs(questions) do
        if q.bufnr == cur_buf or (q.description and q.description.bufnr == cur_buf) then
            return q
        end
    end

    -- 2. Match question whose session owns the current AI chat buffer
    for _, q in ipairs(questions) do
        local slug = q.q and q.q.title_slug
        local s = slug and M.sessions[slug]
        if s and s.bufnr == cur_buf then
            return q
        end
    end

    -- 3. Match any question visible in the current tabpage
    for _, q in ipairs(questions) do
        if q.bufnr and tab_bufs[q.bufnr] then
            return q
        end
    end

    return questions[#questions]
end

---@param html string|nil
---@return string
function M.strip_html(html)
    if not html or html == "" then
        return ""
    end
    local s = html
    s = s:gsub("<br%s*/?>", "\n")
    s = s:gsub("</p>", "\n\n")
    s = s:gsub("</li>", "\n")
    s = s:gsub("<li>", "- ")
    s = s:gsub("<[^>]+>", "")
    local entities = {
        ["&nbsp;"] = " ",
        ["&lt;"] = "<",
        ["&gt;"] = ">",
        ["&amp;"] = "&",
        ["&quot;"] = '"',
        ["&#39;"] = "'",
        ["&le;"] = "<=",
        ["&ge;"] = ">=",
    }
    for k, v in pairs(entities) do
        s = s:gsub(k, v)
    end
    s = s:gsub("\n\n\n+", "\n\n")
    return vim.trim(s)
end

---@param q lc.ui.Question
---@return table
function M.extract_context(q)
    local meta = q.q or {}
    local code = ""
    local ok, lines = pcall(function()
        return q:editor_submit_lines(false)
    end)
    if ok and type(lines) == "string" then
        code = vim.trim(lines)
    elseif q.bufnr and vim.api.nvim_buf_is_valid(q.bufnr) then
        code = vim.trim(table.concat(vim.api.nvim_buf_get_lines(q.bufnr, 0, -1, false), "\n"))
    end

    local tags = {}
    for _, tag in ipairs(meta.topic_tags or {}) do
        if type(tag) == "table" and tag.name then
            table.insert(tags, tag.name)
        elseif type(tag) == "string" then
            table.insert(tags, tag)
        end
    end

    return {
        id = tostring(meta.frontend_id or meta.id or "?"),
        title = meta.title or "Unknown",
        slug = meta.title_slug or "unknown",
        difficulty = meta.difficulty or "Unknown",
        lang = q.lang or config.lang or "python3",
        tags = tags,
        description = M.strip_html(meta.content or meta.translated_content or ""),
        code = code,
    }
end

---@param ctx table
---@return table
function M.get_or_create_session(ctx)
    local s = M.sessions[ctx.slug]
    if not s then
        s = {
            slug = ctx.slug,
            ctx = ctx,
            messages = {},
            last_code = nil,
            busy = false,
            bufnr = nil,
            winid = nil,
            prev_win = nil,
        }
        M.sessions[ctx.slug] = s
    else
        s.ctx = ctx
    end
    return s
end

---@param line string
---@return string|nil, string|nil, boolean
function M.parse_sse_line(line)
    local trimmed = vim.trim(line or "")
    if trimmed == "" then
        return nil, nil, false
    end
    local payload = trimmed:match("^data:%s*(.+)$")
    if not payload then
        return nil, nil, false
    end
    if payload == "[DONE]" then
        return nil, nil, true
    end
    local ok, decoded = pcall(vim.json.decode, payload)
    if not ok or type(decoded) ~= "table" then
        return nil, nil, false
    end
    local choice = decoded.choices and decoded.choices[1]
    local delta = choice and choice.delta
    if not delta then
        return nil, nil, false
    end
    local content = (type(delta.content) == "string") and delta.content or nil
    local reasoning = (type(delta.reasoning_content) == "string") and delta.reasoning_content or nil
    return content, reasoning, false
end

---@param messages table[]
---@param opts { stream?: boolean, on_chunk?: fun(chunk: string), on_done: fun(full_text: string|nil, err: string|nil) }
function M.request(messages, opts)
    local api_key = M.get_api_key()
    if not api_key then
        return opts.on_done(
            nil,
            "未找到 DeepSeek API Key。请设置环境变量 DEEPSEEK_API_KEY，或运行 :Leet ai key 粘贴保存。"
        )
    end

    local cfg = M.get_cfg()
    local api_url = cfg.api_url or "https://api.deepseek.com/chat/completions"
    local model = cfg.model or "deepseek-chat"
    local stream = opts.stream ~= false

    local body_tbl = {
        model = model,
        messages = messages,
        stream = stream,
        temperature = cfg.temperature or 0.3,
    }

    local body_file = config.storage.cache:joinpath("ai_body.json"):absolute()
    vim.fn.writefile({ vim.json.encode(body_tbl) }, body_file)

    local args = {
        "-sS",
        "-X",
        "POST",
        "-H",
        "Content-Type: application/json",
        "-H",
        "Authorization: Bearer " .. api_key,
        "-d",
        "@" .. body_file,
    }
    if stream then
        table.insert(args, 2, "--no-buffer")
    end
    table.insert(args, api_url)

    local acc = {}
    local raw_lines = {}
    local stderr_lines = {}
    local in_reasoning = false

    local job = Job:new({
        command = vim.g.plenary_curl_bin_path or "curl",
        args = args,
        on_stdout = function(_, line)
            if not line then
                return
            end
            table.insert(raw_lines, line)
            if stream then
                local content, reasoning, _ = M.parse_sse_line(line)
                if reasoning and reasoning ~= "" then
                    if not in_reasoning then
                        in_reasoning = true
                        if opts.on_chunk then
                            vim.schedule(function()
                                opts.on_chunk("> *[思考中]* ")
                            end)
                        end
                    end
                end
                if content and content ~= "" then
                    if in_reasoning then
                        in_reasoning = false
                        if opts.on_chunk then
                            vim.schedule(function()
                                opts.on_chunk("\n\n")
                            end)
                        end
                    end
                    table.insert(acc, content)
                    if opts.on_chunk then
                        vim.schedule(function()
                            opts.on_chunk(content)
                        end)
                    end
                end
            end
        end,
        on_stderr = function(_, line)
            if line and line ~= "" then
                table.insert(stderr_lines, line)
            end
        end,
        on_exit = function(_, code)
            vim.schedule(function()
                if code ~= 0 then
                    local err_msg = ("curl 请求失败 (exit=%d): %s"):format(
                        code,
                        table.concat(stderr_lines, " ")
                    )
                    return opts.on_done(nil, err_msg)
                end

                if stream then
                    local full = table.concat(acc, "")
                    if full ~= "" then
                        return opts.on_done(full, nil)
                    end
                    -- Fallback: API returned a non-SSE JSON error payload
                    local raw = table.concat(raw_lines, "\n")
                    local ok, decoded = pcall(vim.json.decode, raw)
                    if ok and type(decoded) == "table" and decoded.error then
                        local emsg = type(decoded.error) == "table" and decoded.error.message
                            or tostring(decoded.error)
                        return opts.on_done(nil, "API 错误: " .. tostring(emsg))
                    end
                    return opts.on_done(nil, "API 返回为空: " .. raw:sub(1, 200))
                else
                    local raw = table.concat(raw_lines, "\n")
                    local ok, decoded = pcall(vim.json.decode, raw)
                    if not ok or type(decoded) ~= "table" then
                        return opts.on_done(nil, "无法解析响应: " .. raw:sub(1, 200))
                    end
                    if decoded.error then
                        local emsg = type(decoded.error) == "table" and decoded.error.message
                            or tostring(decoded.error)
                        return opts.on_done(nil, "API 错误: " .. tostring(emsg))
                    end
                    local msg = decoded.choices
                        and decoded.choices[1]
                        and decoded.choices[1].message
                        and decoded.choices[1].message.content
                    return opts.on_done(msg or "", nil)
                end
            end)
        end,
    })

    job:start()
    return job
end

---@param session table
---@param user_label string
---@param prompt_text string
local function send_turn(session, user_label, prompt_text)
    if session.busy then
        return log.warn("AI 正在回复中，请稍候...")
    end

    local ctx = session.ctx
    local cfg = M.get_cfg()

    if vim.tbl_isempty(session.messages) then
        local sys_prompt = cfg.system_prompt or DEFAULT_SYSTEM_PROMPT
        local problem_context = table.concat({
            sys_prompt,
            "",
            "--- 当前题目信息 ---",
            ("题目: %s. %s (%s)"):format(ctx.id, ctx.title, ctx.difficulty),
            ("Slug: %s | 语言: %s"):format(ctx.slug, ctx.lang),
            (#ctx.tags > 0) and ("标签: " .. table.concat(ctx.tags, ", ")) or "",
            "",
            "题目描述:",
            ctx.description:sub(1, 3500),
        }, "\n")
        table.insert(session.messages, { role = "system", content = problem_context })
    end

    local full_user_msg = prompt_text
    if ctx.code ~= "" and ctx.code ~= session.last_code then
        full_user_msg = full_user_msg
            .. ("\n\n我当前编辑器里的代码 (%s):\n```%s\n%s\n```"):format(
                ctx.lang,
                ctx.lang,
                ctx.code
            )
        session.last_code = ctx.code
    end

    table.insert(session.messages, { role = "user", content = full_user_msg })

    ui.append_lines(session, {
        "---",
        "### You",
        user_label,
        "",
        "### DeepSeek",
        "",
    })

    session.busy = true
    M.request(session.messages, {
        stream = true,
        on_chunk = function(chunk)
            ui.append_chunk(session, chunk)
        end,
        on_done = function(full_text, err)
            session.busy = false
            if err then
                -- Remove failed user turn so user can retry cleanly
                table.remove(session.messages)
                ui.append_lines(session, { "", "**[错误]** " .. err, "" })
                log.error(err)
            else
                table.insert(session.messages, { role = "assistant", content = full_text })
                ui.append_lines(session, { "" })
            end
        end,
    })
end

local function make_callbacks()
    return {
        ask = function()
            M.ask()
        end,
        review = function()
            M.review()
        end,
        hint = function()
            M.hint()
        end,
        save_note = function()
            M.save_note()
        end,
        open_note = function()
            M.open_note()
        end,
        reset = function()
            M.reset()
        end,
    }
end

---@return table|nil
local function open_active_session()
    local q = M.get_current_question()
    if not q then
        log.warn("请先打开一道题目，再使用 AI 题解功能")
        return nil
    end
    local ctx = M.extract_context(q)
    local session = M.get_or_create_session(ctx)
    ui.ensure_window(session, make_callbacks())
    return session
end

function M.chat()
    local session = open_active_session()
    if not session then
        return
    end
    if vim.tbl_isempty(session.messages) then
        M.ask()
    end
end

function M.review()
    local session = open_active_session()
    if not session then
        return
    end
    local prompt = table.concat({
        "请帮我做完整的题解与代码复盘：",
        "1. **点评我的解答**：如果我写了代码，指出具体 bug、边界问题和当前复杂度；如果还没写，跳过此步直接讲思路。",
        "2. **第一性原理推演**：说明看到什么题目信号该想到这个解法，以及如何从暴力法自然推演到最优解。",
        "3. **最优解代码**：给出简洁、面试可直接手写的 " .. session.ctx.lang .. " 最优解，并分析时间/空间复杂度。",
        "4. **面试官高频追问**：列出 1-2 个容易被追问的细节或变形。",
    }, "\n")
    send_turn(session, "请分析我的代码并给出最佳题解（含第一性原理推演）", prompt)
end

function M.hint()
    local session = open_active_session()
    if not session then
        return
    end
    local prompt = table.concat({
        "我卡壳了，请只给我**渐进式思路提示**，绝对不要给出完整代码：",
        "1. 告诉我这道题的核心触发信号是什么；",
        "2. 从最直观的暴力解出发，提示我哪一步在做重复计算、可以往哪个方向优化；",
        "3. 如果我已经有代码，只指出逻辑漏洞的方向，让我自己改。",
    }, "\n")
    send_turn(session, "只要思路提示（不剧透完整代码）", prompt)
end

---@param text? string
function M.ask(text)
    local session = open_active_session()
    if not session then
        return
    end
    local function handle_input(input_text)
        local note_focus = input_text:match("^/note%s*(.*)$")
        if note_focus ~= nil then
            return M.save_note(note_focus ~= "" and note_focus or nil)
        end
        send_turn(session, input_text, input_text)
    end
    if text and vim.trim(text) ~= "" then
        return handle_input(vim.trim(text))
    end
    ui.input(("追问 (%s. %s)"):format(session.ctx.id, session.ctx.title), handle_input)
end

function M.reset()
    local q = M.get_current_question()
    if not q then
        return
    end
    local ctx = M.extract_context(q)
    local session = M.get_or_create_session(ctx)
    if session.busy then
        return log.warn("AI 正在回复中，请稍候再清空")
    end
    session.messages = {}
    session.last_code = nil
    ui.reset_buffer(session)
    log.info("已清空当前题目的 AI 对话")
end

---@param ctx table
---@param note_md string
---@param summary_row string
---@return string, string
function M.write_note_files(ctx, note_md, summary_row)
    local cfg = M.get_cfg()
    local notes_dir = vim.fn.expand(cfg.notes_dir or (vim.fn.stdpath("data") .. "/leetcode-notes"))
    local problems_dir = notes_dir .. "/problems"
    vim.fn.mkdir(problems_dir, "p")

    local note_path = ("%s/%s-%s.md"):format(problems_dir, ctx.id, ctx.slug)
    vim.fn.writefile(vim.split(note_md, "\n", { plain = true }), note_path)

    local log_path = notes_dir .. "/practice-log.md"
    local log_lines
    if vim.fn.filereadable(log_path) == 1 then
        log_lines = vim.fn.readfile(log_path)
    else
        log_lines = {
            "# LeetCode 刷题复盘日志",
            "",
            "| 日期 | 题目 | 难度 | 触发信号与核心推演 | 踩坑 / 备注 | 笔记 |",
            "| :--- | :--- | :---: | :--- | :--- | :--- |",
        }
    end

    local date = os.date("%Y-%m-%d")
    local row = summary_row
    local slug_marker = ("[%s-%s.md]"):format(ctx.id, ctx.slug)
    if not row or vim.trim(row) == "" then
        row = ("| %s | %s. %s | %s | 见复盘笔记 | - | %s(./problems/%s-%s.md) |"):format(
            date,
            ctx.id,
            ctx.title,
            ctx.difficulty,
            slug_marker,
            ctx.id,
            ctx.slug
        )
    end

    local updated = false
    for idx, existing in ipairs(log_lines) do
        if existing:find("| " .. date .. " ", 1, true) == 1 and existing:find(slug_marker, 1, true) then
            log_lines[idx] = row
            updated = true
            break
        end
    end
    if not updated then
        table.insert(log_lines, row)
    end
    vim.fn.writefile(log_lines, log_path)

    return note_path, log_path
end

function M.open_note()
    local q = M.get_current_question()
    if not q then
        return log.warn("请先打开一道题目")
    end
    local ctx = M.extract_context(q)
    local cfg = M.get_cfg()
    local notes_dir = vim.fn.expand(cfg.notes_dir or (vim.fn.stdpath("data") .. "/leetcode-notes"))
    local note_path = ("%s/problems/%s-%s.md"):format(notes_dir, ctx.id, ctx.slug)
    if vim.fn.filereadable(note_path) ~= 1 then
        return log.warn("还没有生成本题笔记，请先按 s 或运行 :Leet ai note")
    end
    vim.cmd("tabedit " .. vim.fn.fnameescape(note_path))
end

---@param extra_focus? string
function M.save_note(extra_focus)
    local session = open_active_session()
    if not session then
        return
    end
    if session.busy then
        return log.warn("AI 正在回复中，请稍候...")
    end

    local ctx = session.ctx
    local date = os.date("%Y-%m-%d")
    local note_messages = vim.deepcopy(session.messages)
    if vim.tbl_isempty(note_messages) then
        table.insert(note_messages, {
            role = "system",
            content = DEFAULT_SYSTEM_PROMPT,
        })
    end

    local focus_line = (extra_focus and vim.trim(extra_focus) ~= "")
        and ("\n用户特别要求重点记录：" .. vim.trim(extra_focus) .. "\n")
        or ""

    local summarize_prompt = table.concat({
        ("请把这道题（%s. %s, %s）以及我当前的代码和我们刚才的多轮讨论，整理成一份精炼的刷题复盘 Markdown 笔记。"):format(
            ctx.id,
            ctx.title,
            ctx.difficulty
        ),
        focus_line,
        "我当前最终代码:",
        ("```%s\n%s\n```"):format(ctx.lang, ctx.code),
        "",
        "请严格按下面格式输出（不要多余开场白）：",
        "1. 第一行输出单行日志表格行，以 `LOG_ROW:` 开头，格式为：",
        ("`LOG_ROW:| %s | %s. %s | %s | <15字内触发信号与推演> | <15字内踩坑点或无> | [%s-%s.md](./problems/%s-%s.md) |`"):format(
            date,
            ctx.id,
            ctx.title,
            ctx.difficulty,
            ctx.id,
            ctx.slug,
            ctx.id,
            ctx.slug
        ),
        "2. 从第二行开始输出完整复盘 Markdown，包含：",
        ("   - `# %s. %s (%s)`"):format(ctx.id, ctx.title, ctx.difficulty),
        "   - `## 触发信号`",
        "   - `## 第一性原理推演`",
        "   - `## 我的踩坑与讨论收获`",
        "   - `## 最优解代码与复杂度`",
    }, "\n")

    table.insert(note_messages, { role = "user", content = summarize_prompt })

    session.busy = true
    log.info("正在用 DeepSeek 生成/更新刷题复盘笔记...")
    M.request(note_messages, {
        stream = false,
        on_done = function(full_text, err)
            session.busy = false
            if err then
                return log.error(err)
            end

            local lines = vim.split((full_text or ""):gsub("\r\n", "\n"), "\n", { plain = true })
            local summary_row = nil
            local body_lines = {}
            for _, line in ipairs(lines) do
                local matched_row = line:match("^`?LOG_ROW:%s*(|.+|)`?$")
                if matched_row and not summary_row then
                    summary_row = matched_row
                else
                    table.insert(body_lines, line)
                end
            end
            local note_md = vim.trim(table.concat(body_lines, "\n"))
            if note_md == "" then
                note_md = full_text or ""
            end

            local note_path, log_path = M.write_note_files(ctx, note_md, summary_row)
            table.insert(session.messages, {
                role = "assistant",
                content = "[已将当前讨论整理并保存为刷题笔记]\n" .. note_md,
            })
            ui.append_lines(session, {
                "---",
                ("> ✅ 已保存/更新刷题笔记: `%s`（按 `o` 可直接打开）"):format(note_path),
                ("> ✅ 已更新刷题日志: `%s`"):format(log_path),
                "> 你可以继续按 `a` 追问，讨论出新收获后随时再按 `s` 或输入 `/note 侧重点` 覆盖更新笔记。",
                "",
            })
            log.info("刷题笔记已保存到 " .. note_path)
        end,
    })
end

return M
