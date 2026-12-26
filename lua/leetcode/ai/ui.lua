local M = {}

local HEADER_LINES = {
    "# LeetCode AI Coach (DeepSeek)",
    "> `[a/i/Enter]` 追问(支持 `/note 侧重点`)  |  `[r]` 点评代码  |  `[h]` 提示  |  `[s]` 写/更新笔记  |  `[o]` 打开笔记  |  `[x]` 清空  |  `[q]` 关闭",
    "",
}

---@param bufnr integer
---@return boolean
local function is_valid_buf(bufnr)
    return bufnr ~= nil and vim.api.nvim_buf_is_valid(bufnr)
end

---@param winid integer
---@return boolean
local function is_valid_win(winid)
    return winid ~= nil and vim.api.nvim_win_is_valid(winid)
end

---@param session table
---@param callbacks table
function M.ensure_window(session, callbacks)
    if not is_valid_buf(session.bufnr) then
        local bufnr = vim.api.nvim_create_buf(false, true)
        session.bufnr = bufnr

        vim.bo[bufnr].buftype = "nofile"
        vim.bo[bufnr].bufhidden = "hide"
        vim.bo[bufnr].swapfile = false
        vim.bo[bufnr].filetype = "markdown"
        vim.bo[bufnr].modifiable = true
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, HEADER_LINES)
        vim.bo[bufnr].modifiable = false

        local map = function(lhs, fn, desc)
            vim.keymap.set("n", lhs, fn, { buffer = bufnr, silent = true, desc = desc })
        end
        map("a", callbacks.ask, "AI Coach: Ask follow-up")
        map("i", callbacks.ask, "AI Coach: Ask follow-up")
        map("<CR>", callbacks.ask, "AI Coach: Ask follow-up")
        map("r", callbacks.review, "AI Coach: Review current code")
        map("h", callbacks.hint, "AI Coach: Get hint")
        map("s", callbacks.save_note, "AI Coach: Save practice note")
        map("o", callbacks.open_note, "AI Coach: Open saved note")
        map("x", callbacks.reset, "AI Coach: Reset conversation")
        map("q", function()
            M.close(session)
        end, "AI Coach: Close window")
    end

    if not is_valid_win(session.winid) then
        local prev_win = vim.api.nvim_get_current_win()
        vim.cmd("botright vsplit")
        local winid = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_buf(winid, session.bufnr)

        local width = math.max(48, math.floor(vim.o.columns * 0.42))
        pcall(vim.api.nvim_win_set_width, winid, width)

        vim.wo[winid].wrap = true
        vim.wo[winid].linebreak = true
        vim.wo[winid].number = false
        vim.wo[winid].relativenumber = false
        vim.wo[winid].signcolumn = "no"
        vim.wo[winid].conceallevel = 2
        vim.wo[winid].winfixwidth = true

        session.winid = winid
        if is_valid_win(prev_win) then
            session.prev_win = prev_win
        end
    else
        vim.api.nvim_set_current_win(session.winid)
    end
end

---@param session table
function M.close(session)
    if is_valid_win(session.winid) then
        vim.api.nvim_win_close(session.winid, true)
    end
    session.winid = nil
    if is_valid_win(session.prev_win) then
        pcall(vim.api.nvim_set_current_win, session.prev_win)
    end
end

---@param session table
function M.reset_buffer(session)
    if not is_valid_buf(session.bufnr) then
        return
    end
    vim.bo[session.bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(session.bufnr, 0, -1, false, HEADER_LINES)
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
function M.input(prompt, on_submit)
    local ok_nui, NuiInput = pcall(require, "nui.input")
    if ok_nui then
        local popup = NuiInput({
            position = "50%",
            size = {
                width = math.min(80, math.floor(vim.o.columns * 0.65)),
            },
            border = {
                style = "rounded",
                text = {
                    top = " " .. prompt .. " ",
                    top_align = "center",
                    bottom = " <CR> 发送 | <Esc> 取消 ",
                    bottom_align = "center",
                },
            },
            win_options = {
                winhighlight = "Normal:Normal,FloatBorder:FloatBorder",
            },
        }, {
            prompt = "> ",
            default_value = "",
            on_submit = function(value)
                value = vim.trim(value or "")
                if value ~= "" then
                    vim.schedule(function()
                        on_submit(value)
                    end)
                end
            end,
        })
        popup:mount()
        popup:map("n", "<Esc>", function()
            popup:unmount()
        end, { noremap = true })
        popup:map("i", "<Esc>", function()
            popup:unmount()
        end, { noremap = true })
    else
        vim.ui.input({ prompt = prompt .. ": " }, function(value)
            value = vim.trim(value or "")
            if value ~= "" then
                on_submit(value)
            end
        end)
    end
end

return M
