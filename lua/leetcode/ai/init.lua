local Job = require("plenary.job")
local config = require("leetcode.config")
local log = require("leetcode.logger")
local ui = require("leetcode.ai.ui")

local M = {}

local DEFAULT_SYSTEM_PROMPT = [[你是一位面向大厂算法面试（小米、字节跳动等）的算法教练，擅长第一性原理推演。
回答原则：
1. 用简体中文回答，排版简洁清晰，代码和要点分明。
2. 分析用户代码时，直接指出具体 bug、边界条件漏洞、时间与空间复杂度。
3. 讲解最优解时，先讲「看到什么信号触发这个思路」和「如何从暴力解自然推演到最优解」，再给简洁、面试级代码。
4. 支持多轮追问；用户只要提示时，绝不直接剧透完整代码。
5. 你拥有 `save_practice_note` 和 `read_existing_note` 两个本地工具：
   - 当用户要求记录、整理、保存、更新刷题笔记或复盘记录时，先按需用 `read_existing_note` 查看已有笔记，再调用 `save_practice_note` 把完整精炼的复盘写到硬盘。
   - 不要在用户没要求时主动写文件；写完后简短确认保存的内容即可。]]

local TOOLS_SCHEMA = {
    {
        type = "function",
        ["function"] = {
            name = "read_existing_note",
            description = "读取当前题目已保存的本地刷题复盘笔记（如果存在），便于合并补充新收获而不丢失旧内容。",
            parameters = {
                type = "object",
                properties = vim.empty_dict(),
            },
        },
    },
    {
        type = "function",
        ["function"] = {
            name = "save_practice_note",
            description = "将当前题目的刷题复盘笔记写入本地 Markdown 文件，并自动更新 practice-log.md 总日志表（同日同题原地更新不重复）。",
            parameters = {
                type = "object",
                properties = {
                    log_signal = {
                        type = "string",
                        description = "15字以内的触发信号与核心推演摘要（用于日志表）",
                    },
                    log_pitfall = {
                        type = "string",
                        description = "15字以内的用户踩坑点或易错边界（无则填“无”）",
                    },
                    note_markdown = {
                        type = "string",
                        description = "完整的 Markdown 复盘笔记，包含：# 题号. 标题 (难度)、## 触发信号、## 第一性原理推演、## 我的踩坑与讨论收获、## 最优解代码与复杂度",
                    },
                },
                required = { "log_signal", "log_pitfall", "note_markdown" },
            },
        },
    },
}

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
    ui.prompt_secret("DeepSeek API Key (sk-...)", function(val)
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

    for _, q in ipairs(questions) do
        if q.bufnr == cur_buf or (q.description and q.description.bufnr == cur_buf) then
            return q
        end
    end

    for _, q in ipairs(questions) do
        local slug = q.q and q.q.title_slug
        local s = slug and M.sessions[slug]
        if s and (s.bufnr == cur_buf or s.input_bufnr == cur_buf) then
            return q
        end
    end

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
            input_bufnr = nil,
            input_winid = nil,
            prev_win = nil,
            ui_state = "Ready",
        }
        M.sessions[ctx.slug] = s
    else
        s.ctx = ctx
    end
    return s
end

---@param ctx table
---@return string, string
function M.note_paths(ctx)
    local cfg = M.get_cfg()
    local notes_dir = vim.fn.expand(cfg.notes_dir or (vim.fn.stdpath("data") .. "/leetcode-notes"))
    local note_path = ("%s/problems/%s-%s.md"):format(notes_dir, ctx.id, ctx.slug)
    local log_path = notes_dir .. "/practice-log.md"
    return note_path, log_path
end

---@param ctx table
---@param note_md string
---@param summary_row string|nil
---@return string, string
function M.write_note_files(ctx, note_md, summary_row)
    local note_path, log_path = M.note_paths(ctx)
    vim.fn.mkdir(vim.fn.fnamemodify(note_path, ":h"), "p")

    vim.fn.writefile(vim.split(note_md, "\n", { plain = true }), note_path)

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
    local slug_marker = ("[%s-%s.md]"):format(ctx.id, ctx.slug)
    local row = summary_row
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

---@param ctx table
---@param name string
---@param args_json string
---@return table
function M.execute_tool(ctx, name, args_json)
    if name == "read_existing_note" then
        local note_path = M.note_paths(ctx)
        if vim.fn.filereadable(note_path) == 1 then
            return {
                exists = true,
                path = note_path,
                content = table.concat(vim.fn.readfile(note_path), "\n"),
            }
        end
        return { exists = false, path = note_path }
    end

    if name == "save_practice_note" then
        local ok, args = pcall(vim.json.decode, args_json or "{}")
        if not ok or type(args) ~= "table" then
            return { ok = false, error = "Invalid JSON arguments: " .. tostring(args) }
        end
        local note_md = vim.trim(tostring(args.note_markdown or ""))
        if note_md == "" then
            return { ok = false, error = "note_markdown is required" }
        end
        local date = os.date("%Y-%m-%d")
        local sig = tostring(args.log_signal or "见复盘笔记"):gsub("|", "/"):gsub("\n", " ")
        local pit = tostring(args.log_pitfall or "无"):gsub("|", "/"):gsub("\n", " ")
        local row = ("| %s | %s. %s | %s | %s | %s | [%s-%s.md](./problems/%s-%s.md) |"):format(
            date,
            ctx.id,
            ctx.title,
            ctx.difficulty,
            sig,
            pit,
            ctx.id,
            ctx.slug,
            ctx.id,
            ctx.slug
        )
        local note_path, log_path = M.write_note_files(ctx, note_md, row)
        return {
            ok = true,
            note_path = note_path,
            log_path = log_path,
        }
    end

    return { ok = false, error = "Unknown tool: " .. tostring(name) }
end

---@param line string
---@return table|nil, boolean
function M.parse_sse_delta(line)
    local trimmed = vim.trim(line or "")
    if trimmed == "" then
        return nil, false
    end
    local payload = trimmed:match("^data:%s*(.+)$")
    if not payload then
        return nil, false
    end
    if payload == "[DONE]" then
        return nil, true
    end
    local ok, decoded = pcall(vim.json.decode, payload)
    if not ok or type(decoded) ~= "table" then
        return nil, false
    end
    local choice = decoded.choices and decoded.choices[1]
    local delta = choice and choice.delta
    if type(delta) ~= "table" then
        return nil, false
    end
    return delta, false
end

---@param tool_calls_map table<integer, table>
---@param delta_tcs table[]
function M.merge_tool_call_deltas(tool_calls_map, delta_tcs)
    for _, tc in ipairs(delta_tcs) do
        local idx = (tc.index or 0) + 1
        local cur = tool_calls_map[idx]
        if not cur then
            cur = {
                id = tc.id or ("call_" .. idx),
                type = tc.type or "function",
                ["function"] = {
                    name = "",
                    arguments = "",
                },
            }
            tool_calls_map[idx] = cur
        end
        if tc.id and tc.id ~= "" then
            cur.id = tc.id
        end
        if type(tc["function"]) == "table" then
            if type(tc["function"].name) == "string" then
                cur["function"].name = cur["function"].name .. tc["function"].name
            end
            if type(tc["function"].arguments) == "string" then
                cur["function"].arguments = cur["function"].arguments .. tc["function"].arguments
            end
        end
    end
end

---@param messages table[]
---@param opts { stream?: boolean, enable_tools?: boolean, on_chunk?: fun(chunk: string), on_state?: fun(state: string), on_done: fun(result: { content: string, tool_calls: table[] }|nil, err: string|nil) }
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
    if opts.enable_tools ~= false and cfg.tools ~= false then
        body_tbl.tools = TOOLS_SCHEMA
    end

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
    local tool_calls_map = {}
    local raw_lines = {}
    local stderr_lines = {}
    local state_sent = false

    local job = Job:new({
        command = vim.g.plenary_curl_bin_path or "curl",
        args = args,
        on_stdout = function(_, line)
            if not line then
                return
            end
            table.insert(raw_lines, line)
            if not stream then
                return
            end
            local delta, _ = M.parse_sse_delta(line)
            if not delta then
                return
            end

            if type(delta.reasoning_content) == "string" and delta.reasoning_content ~= "" then
                if opts.on_state and not state_sent then
                    state_sent = true
                    vim.schedule(function()
                        opts.on_state("Reasoning...")
                    end)
                end
            end

            if type(delta.tool_calls) == "table" and #delta.tool_calls > 0 then
                M.merge_tool_call_deltas(tool_calls_map, delta.tool_calls)
                if opts.on_state then
                    vim.schedule(function()
                        opts.on_state("Using Tool...")
                    end)
                end
            end

            if type(delta.content) == "string" and delta.content ~= "" then
                if opts.on_state and not state_sent then
                    state_sent = true
                    vim.schedule(function()
                        opts.on_state("Streaming...")
                    end)
                end
                table.insert(acc, delta.content)
                if opts.on_chunk then
                    vim.schedule(function()
                        opts.on_chunk(delta.content)
                    end)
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

                local tool_calls = {}
                local indices = {}
                for k in pairs(tool_calls_map) do
                    table.insert(indices, k)
                end
                table.sort(indices)
                for _, k in ipairs(indices) do
                    table.insert(tool_calls, tool_calls_map[k])
                end

                local full = table.concat(acc, "")
                if full ~= "" or #tool_calls > 0 then
                    return opts.on_done({ content = full, tool_calls = tool_calls }, nil)
                end

                local raw = table.concat(raw_lines, "\n")
                local ok, decoded = pcall(vim.json.decode, raw)
                if ok and type(decoded) == "table" and decoded.error then
                    local emsg = type(decoded.error) == "table" and decoded.error.message
                        or tostring(decoded.error)
                    return opts.on_done(nil, "API 错误: " .. tostring(emsg))
                end
                return opts.on_done(nil, "API 返回为空: " .. raw:sub(1, 200))
            end)
        end,
    })

    job:start()
    return job
end

---@param session table
---@param depth integer
local function run_model_turn(session, depth)
    ui.update_winbar(session, "Thinking...")
    local streamed_any_text = false

    M.request(session.messages, {
        stream = true,
        enable_tools = depth < 3,
        on_state = function(state)
            ui.update_winbar(session, state)
        end,
        on_chunk = function(chunk)
            if not streamed_any_text then
                streamed_any_text = true
                ui.append_lines(session, { "### 󰚩 DeepSeek", "" })
            end
            ui.append_chunk(session, chunk)
        end,
        on_done = function(res, err)
            if err then
                session.busy = false
                ui.update_winbar(session, "Ready")
                if depth == 0 then
                    table.remove(session.messages)
                end
                ui.append_lines(session, { "", "> **错误**：" .. err, "" })
                log.error(err)
                return
            end

            if res.tool_calls and #res.tool_calls > 0 then
                local assistant_msg = {
                    role = "assistant",
                    content = (res.content ~= "" and res.content) or vim.NIL,
                    tool_calls = res.tool_calls,
                }
                table.insert(session.messages, assistant_msg)

                for _, tc in ipairs(res.tool_calls) do
                    local fn_name = tc["function"] and tc["function"].name or "unknown"
                    local fn_args = tc["function"] and tc["function"].arguments or "{}"
                    ui.update_winbar(session, "Running " .. fn_name .. "...")

                    local tool_res = M.execute_tool(session.ctx, fn_name, fn_args)
                    table.insert(session.messages, {
                        role = "tool",
                        tool_call_id = tc.id,
                        content = vim.json.encode(tool_res),
                    })

                    if fn_name == "save_practice_note" and tool_res.ok then
                        ui.append_lines(session, {
                            "",
                            ("> 󰈙 **已自动保存刷题笔记**：`%s`（按 `o` 打开）"):format(
                                tool_res.note_path
                            ),
                            ("> 󰃭 **已更新刷题日志**：`%s`"):format(tool_res.log_path),
                            "",
                        })
                        log.info("刷题笔记已保存: " .. tool_res.note_path)
                    elseif fn_name == "read_existing_note" then
                        ui.append_lines(session, {
                            "",
                            ("> 󰈞 **读取已有笔记**：%s"):format(
                                tool_res.exists and "已加载历史记录" or "尚无历史笔记，将新建"
                            ),
                            "",
                        })
                    elseif not tool_res.ok then
                        ui.append_lines(session, {
                            "",
                            ("> **工具执行失败** (`%s`): %s"):format(
                                fn_name,
                                tostring(tool_res.error)
                            ),
                            "",
                        })
                    end
                end

                return run_model_turn(session, depth + 1)
            end

            session.busy = false
            ui.update_winbar(session, "Ready")
            table.insert(session.messages, { role = "assistant", content = res.content })
            ui.append_lines(session, { "" })
        end,
    })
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

    local label_lines = vim.split(user_label, "\n", { plain = true })
    local block = { "---", "### 󰀄 You" }
    vim.list_extend(block, label_lines)
    table.insert(block, "")
    ui.append_lines(session, block)

    session.busy = true
    run_model_turn(session, 0)
end

local function make_callbacks()
    return {
        submit = function(text)
            M.ask(text)
        end,
        review = function()
            M.review()
        end,
        hint = function()
            M.hint()
        end,
        open_note = function()
            M.open_note()
        end,
        reset = function()
            M.reset()
        end,
    }
end

---@param opts? { focus?: "chat" | "input", insert?: boolean }
---@return table|nil
local function open_active_session(opts)
    local q = M.get_current_question()
    if not q then
        log.warn("请先打开一道题目，再使用 AI 题解功能")
        return nil
    end
    local ctx = M.extract_context(q)
    local session = M.get_or_create_session(ctx)
    session.question = q
    ui.ensure_window(session, make_callbacks(), opts)
    return session
end

function M.chat()
    local q = M.get_current_question()
    if not q then
        return log.warn("请先打开一道题目，再使用 AI 题解功能")
    end
    local ctx = M.extract_context(q)
    local session = M.get_or_create_session(ctx)
    session.question = q
    if ui.is_open(session) and ui.is_focused(session) then
        return ui.close(session)
    end
    ui.ensure_window(session, make_callbacks(), { focus = "input", insert = true })
end

function M.review()
    local session = open_active_session({ focus = "chat" })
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
    send_turn(session, "点评我的代码并给出最佳题解（含第一性原理推演）", prompt)
end

function M.hint()
    local session = open_active_session({ focus = "chat" })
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
    local session = open_active_session({ focus = "chat" })
    if not session then
        return
    end
    if text and vim.trim(text) ~= "" then
        return send_turn(session, vim.trim(text), vim.trim(text))
    end
    ui.focus_input(session, true)
end

function M.save_note()
    M.ask("请调用 save_practice_note 工具，把这道题、我的最新代码和我们刚才的讨论整理写入本地刷题复盘笔记并更新日志。")
end

function M.open_note()
    local q = M.get_current_question()
    if not q then
        return log.warn("请先打开一道题目")
    end
    local ctx = M.extract_context(q)
    local note_path = M.note_paths(ctx)
    if vim.fn.filereadable(note_path) ~= 1 then
        return log.warn("还没有生成本题笔记，直接在对话里说「帮我写进刷题记录」即可自动生成")
    end
    vim.cmd("tabedit " .. vim.fn.fnameescape(note_path))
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

return M
