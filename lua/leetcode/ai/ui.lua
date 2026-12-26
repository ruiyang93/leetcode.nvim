local M = {}

local augroup = vim.api.nvim_create_augroup("LeetCodeAiUI", { clear = true })

---@param bufnr integer|nil
---@return boolean
local function is_valid_buf(bufnr)
    return bufnr ~= nil and vim.api.nvim_buf_is_valid(bufnr)
end

---@param winid integer|nil
---@return boolean
local function is_valid_win(winid)
    return winid ~= nil and vim.api.nvim_win_is_valid(winid)
end

local function setup_highlights()
    vim.api.nvim_set_hl(0, "LeetAiWinBar", { fg = "#c0caf5", bg = "#1f2335", bold = true })
    vim.api.nvim_set_hl(0, "LeetAiWinBarDim", { fg = "#7aa2f7", bg = "#1f2335" })
    vim.api.nvim_set_hl(0, "LeetAiStatusOk", { fg = "#9ece6a", bg = "#1f2335", bold = true })
    vim.api.nvim_set_hl(0, "LeetAiStatusBusy", { fg = "#e0af68", bg = "#1f2335", bold = true })
    vim.api.nvim_set_hl(0, "LeetAiInputBar", { fg = "#7dcfff", bg = "#1f2335", bold = true })
    vim.api.nvim_set_hl(0, "LeetAiStatusLine", { fg = "#565f89", bg = "#16161e" })
end

---@param session table
---@param state? string
function M.update_winbar(session, state)
    session.ui_state = state or session.ui_state or "Ready"
    if not is_valid_win(session.winid) then
        return
    end
    local ctx = session.ctx or {}
    local win_w = vim.api.nvim_win_get_width(session.winid)
    local is_busy = session.ui_state ~= "Ready"
    local status_hl = is_busy and "%#LeetAiStatusBusy#" or "%#LeetAiStatusOk#"
    local status_icon = is_busy and "󰔟 " or "● "
    local short_state = session.ui_state:gsub("%.%.%.$", "")

    local raw_title = ("#%s %s"):format(ctx.id or "?", ctx.title or "LeetCode")
    local max_title = math.max(6, win_w - #short_state - 20)
    if #raw_title > max_title then
        raw_title = raw_title:sub(1, math.max(4, max_title - 1)) .. "…"
    end

    local bar = table.concat({
        "%#LeetAiWinBar# 󰚩 AI ",
        "%#LeetAiWinBarDim#· ",
        raw_title,
        " %=",
        status_hl,
        status_icon,
        short_state,
        " %*",
    })
    pcall(vim.api.nvim_set_option_value, "winbar", bar, { win = session.winid })
end

---@param session table
---@return boolean
function M.is_open(session)
    return is_valid_win(session.winid) or is_valid_win(session.input_winid)
end

---@param session table
---@return boolean
function M.is_focused(session)
    local cur = vim.api.nvim_get_current_win()
    return cur == session.winid or cur == session.input_winid
end

---@param session table
---@param enter_insert? boolean
function M.focus_input(session, enter_insert)
    if not is_valid_win(session.input_winid) then
        return
    end
    vim.api.nvim_set_current_win(session.input_winid)
    if enter_insert then
        vim.cmd("startinsert")
    end
end

---@param session table
function M.focus_chat(session)
    if not is_valid_win(session.winid) then
        return
    end
    vim.cmd("stopinsert")
    vim.api.nvim_set_current_win(session.winid)
end

---@param session table
---@param callbacks table
---@param opts? { focus?: "chat" | "input", insert?: boolean }
function M.ensure_window(session, callbacks, opts)
    opts = opts or {}
    setup_highlights()

    -- 1. Create Chat Buffer
    if not is_valid_buf(session.bufnr) then
        local bufnr = vim.api.nvim_create_buf(false, true)
        session.bufnr = bufnr

        vim.bo[bufnr].buftype = "nofile"
        vim.bo[bufnr].bufhidden = "hide"
        vim.bo[bufnr].swapfile = false
        vim.bo[bufnr].filetype = "markdown"
        vim.bo[bufnr].modifiable = true
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
            "> 欢迎使用 **DeepSeek AI Coach**。在下方输入框直接提问，或按 `r` 点评代码、`h` 获取思路提示。",
            "> 讨论完后直接说 **「帮我写进刷题记录」**，AI 会自动调用工具保存笔记并更新日志。",
            "",
        })
        vim.bo[bufnr].modifiable = false

        local map = function(lhs, fn, desc)
            vim.keymap.set("n", lhs, fn, { buffer = bufnr, silent = true, desc = desc })
        end
        map("i", function()
            M.focus_input(session, true)
        end, "AI Coach: Focus input")
        map("a", function()
            M.focus_input(session, true)
        end, "AI Coach: Focus input")
        map("<Tab>", function()
            M.focus_input(session, false)
        end, "AI Coach: Switch to input")
        map("r", callbacks.review, "AI Coach: Review current code")
        map("h", callbacks.hint, "AI Coach: Get hint")
        map("o", callbacks.open_note, "AI Coach: Open saved note")
        map("x", callbacks.reset, "AI Coach: Clear chat")
        map("q", function()
            M.close(session)
        end, "AI Coach: Close sidebar")
    end

    -- 2. Create Docked Input Buffer
    if not is_valid_buf(session.input_bufnr) then
        local ibuf = vim.api.nvim_create_buf(false, true)
        session.input_bufnr = ibuf

        vim.bo[ibuf].buftype = "nofile"
        vim.bo[ibuf].bufhidden = "hide"
        vim.bo[ibuf].swapfile = false
        vim.bo[ibuf].filetype = "markdown"
        vim.bo[ibuf].modifiable = true

        local function submit_input()
            if not is_valid_buf(session.input_bufnr) then
                return
            end
            local lines = vim.api.nvim_buf_get_lines(session.input_bufnr, 0, -1, false)
            local text = vim.trim(table.concat(lines, "\n"))
            if text == "" then
                return
            end
            vim.api.nvim_buf_set_lines(session.input_bufnr, 0, -1, false, { "" })
            vim.cmd("stopinsert")
            M.focus_chat(session)
            vim.schedule(function()
                callbacks.submit(text)
            end)
        end

        vim.keymap.set({ "n", "i" }, "<CR>", submit_input, {
            buffer = ibuf,
            silent = true,
            desc = "AI Coach: Send message",
        })
        vim.keymap.set("i", "<C-j>", "<CR>", {
            buffer = ibuf,
            silent = true,
            noremap = true,
            desc = "AI Coach: Newline",
        })
        vim.keymap.set("i", "<S-CR>", "<CR>", {
            buffer = ibuf,
            silent = true,
            noremap = true,
            desc = "AI Coach: Newline",
        })
        vim.keymap.set("n", "<Tab>", function()
            M.focus_chat(session)
        end, { buffer = ibuf, silent = true, desc = "AI Coach: Switch to chat" })
        vim.keymap.set("n", "q", function()
            M.close(session)
        end, { buffer = ibuf, silent = true, desc = "AI Coach: Close sidebar" })
        vim.keymap.set("n", "r", callbacks.review, { buffer = ibuf, silent = true })
        vim.keymap.set("n", "h", callbacks.hint, { buffer = ibuf, silent = true })
        vim.keymap.set("n", "o", callbacks.open_note, { buffer = ibuf, silent = true })
    end

    -- 3. Open Docked Right Sidebar (Top: Chat, Bottom: Input)
    if not is_valid_win(session.winid) then
        local prev_win = vim.api.nvim_get_current_win()
        if prev_win ~= session.input_winid then
            session.prev_win = prev_win
        end

        -- Auto-hide left description pane on narrower terminals so code isn't squeezed
        local q = session.question
        if vim.o.columns < 170 and q and q.description and is_valid_win(q.description.winid) then
            pcall(function()
                q.description:hide()
                session._hid_desc = true
            end)
        end

        vim.cmd("botright vsplit")
        local chat_win = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_buf(chat_win, session.bufnr)

        local width = math.max(44, math.floor(vim.o.columns * 0.46))
        pcall(vim.api.nvim_win_set_width, chat_win, width)

        vim.wo[chat_win].wrap = true
        vim.wo[chat_win].linebreak = true
        vim.wo[chat_win].breakindent = true
        vim.wo[chat_win].number = false
        vim.wo[chat_win].relativenumber = false
        vim.wo[chat_win].signcolumn = "no"
        vim.wo[chat_win].foldcolumn = "0"
        vim.wo[chat_win].cursorline = false
        vim.wo[chat_win].conceallevel = 2
        vim.wo[chat_win].concealcursor = "nc"
        vim.wo[chat_win].winfixwidth = true
        pcall(vim.api.nvim_set_option_value, "statuscolumn", "  ", { win = chat_win })
        pcall(
            vim.api.nvim_set_option_value,
            "statusline",
            "%#LeetAiStatusLine#  r Review · h Hint · i Ask · o Note · x Clear · q Close %=",
            { win = chat_win }
        )

        session.winid = chat_win
        M.update_winbar(session, session.ui_state or "Ready")
    end

    if not is_valid_win(session.input_winid) then
        vim.api.nvim_set_current_win(session.winid)
        vim.cmd("belowright 4split")
        local input_win = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_buf(input_win, session.input_bufnr)

        vim.wo[input_win].wrap = true
        vim.wo[input_win].linebreak = true
        vim.wo[input_win].breakindent = true
        vim.wo[input_win].number = false
        vim.wo[input_win].relativenumber = false
        vim.wo[input_win].signcolumn = "no"
        vim.wo[input_win].foldcolumn = "0"
        vim.wo[input_win].cursorline = false
        vim.wo[input_win].winfixheight = true
        vim.wo[input_win].winfixwidth = true
        pcall(vim.api.nvim_set_option_value, "statuscolumn", "  ", { win = input_win })
        pcall(
            vim.api.nvim_set_option_value,
            "winbar",
            "%#LeetAiInputBar# 󰍡 Ask %= %#LeetAiWinBarDim#<CR> Send · <C-j> ↵ · <Tab> Chat %*",
            { win = input_win }
        )
        pcall(
            vim.api.nvim_set_option_value,
            "statusline",
            "%#LeetAiStatusLine#  Tip: 说「写进刷题记录」可自动保存笔记 %=",
            { win = input_win }
        )

        session.input_winid = input_win

        -- Keep both panes synced: closing one closes its sibling cleanly
        vim.api.nvim_create_autocmd("WinClosed", {
            group = augroup,
            pattern = { tostring(session.winid), tostring(session.input_winid) },
            once = true,
            callback = function()
                vim.schedule(function()
                    M.close(session)
                end)
            end,
        })
    end

    if opts.focus == "input" then
        M.focus_input(session, opts.insert == true)
    else
        M.focus_chat(session)
    end
end

---@param session table
function M.close(session)
    if session._closing then
        return
    end
    session._closing = true

    local chat_win = session.winid
    local input_win = session.input_winid
    session.winid = nil
    session.input_winid = nil

    if is_valid_win(input_win) then
        pcall(vim.api.nvim_win_close, input_win, true)
    end
    if is_valid_win(chat_win) then
        pcall(vim.api.nvim_win_close, chat_win, true)
    end
    if session._hid_desc and session.question and session.question.description then
        session._hid_desc = false
        pcall(function()
            session.question.description:show()
        end)
    end
    if is_valid_win(session.prev_win) then
        pcall(vim.api.nvim_set_current_win, session.prev_win)
    end
    session._closing = false
end

---@param session table
function M.reset_buffer(session)
    if not is_valid_buf(session.bufnr) then
        return
    end
    vim.bo[session.bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(session.bufnr, 0, -1, false, {
        "> 对话已清空。在下方输入问题，或按 `r` 点评代码、`h` 获取思路提示。",
        "",
    })
    vim.bo[session.bufnr].modifiable = false
end

---@param session table
---@param lines string[]
function M.append_lines(session, lines)
    if not is_valid_buf(session.bufnr) then
        return
    end
    vim.bo[session.bufnr].modifiable = true
    local line_count = vim.api.nvim_buf_line_count(session.bufnr)
    vim.api.nvim_buf_set_lines(session.bufnr, line_count, line_count, false, lines)
    vim.bo[session.bufnr].modifiable = false
    M.scroll_bottom(session)
end

---@param session table
---@param text string
function M.append_chunk(session, text)
    if not is_valid_buf(session.bufnr) or not text or text == "" then
        return
    end
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    local parts = vim.split(text, "\n", { plain = true })

    vim.bo[session.bufnr].modifiable = true
    local last_idx = vim.api.nvim_buf_line_count(session.bufnr) - 1
    local last_line = vim.api.nvim_buf_get_lines(session.bufnr, last_idx, last_idx + 1, false)[1] or ""
    parts[1] = last_line .. parts[1]
    vim.api.nvim_buf_set_lines(session.bufnr, last_idx, last_idx + 1, false, parts)
    vim.bo[session.bufnr].modifiable = false
    M.scroll_bottom(session)
end

---@param session table
function M.scroll_bottom(session)
    if is_valid_win(session.winid) and is_valid_buf(session.bufnr) then
        local last = vim.api.nvim_buf_line_count(session.bufnr)
        pcall(vim.api.nvim_win_set_cursor, session.winid, { last, 0 })
    end
end

---@param prompt string
---@param on_submit fun(text: string)
function M.prompt_secret(prompt, on_submit)
    vim.ui.input({ prompt = prompt .. ": " }, function(value)
        value = vim.trim(value or "")
        if value ~= "" then
            on_submit(value)
        end
    end)
end

return M
