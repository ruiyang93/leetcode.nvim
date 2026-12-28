local log = require("leetcode.logger")
local config = require("leetcode.config")
local default_banks = require("leetcode.config.banks")
local problemlist = require("leetcode.cache.problemlist")

local M = {}

---@type { name: string, slugs: string[], last_index?: integer } | nil
M.active = nil

---@return string
local function active_cache_path()
    return config.storage.cache:joinpath("active_bank.json"):absolute()
end

---@param name string
---@param questions lc.cache.Question[]
function M.set_active(name, questions)
    local slugs = {}
    for _, q in ipairs(questions or {}) do
        if q.title_slug then
            table.insert(slugs, q.title_slug)
        end
    end
    M.active = {
        name = name,
        slugs = slugs,
        last_index = 0,
    }
    pcall(function()
        vim.fn.writefile({ vim.json.encode({ name = name, slugs = slugs }) }, active_cache_path())
    end)
end

---@return { name: string, slugs: string[], last_index?: integer } | nil
function M.get_active()
    if M.active and not vim.tbl_isempty(M.active.slugs or {}) then
        return M.active
    end
    local path = active_cache_path()
    if vim.fn.filereadable(path) == 1 then
        local ok, data = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
        if ok and type(data) == "table" and type(data.slugs) == "table" and #data.slugs > 0 then
            M.active = {
                name = data.name or "Active Bank",
                slugs = data.slugs,
                last_index = 0,
            }
            return M.active
        end
    end
    return nil
end

---@return string|nil
local function current_open_slug()
    local questions = (_Lc_state and _Lc_state.questions) or {}
    if vim.tbl_isempty(questions) then
        return nil
    end

    local cur_buf = vim.api.nvim_get_current_buf()
    local cur_tab = vim.api.nvim_get_current_tabpage()
    local tab_bufs = {}
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(cur_tab)) do
        tab_bufs[vim.api.nvim_win_get_buf(w)] = true
    end

    for _, q in ipairs(questions) do
        if q.bufnr == cur_buf or (q.description and q.description.bufnr == cur_buf) then
            return q.q and q.q.title_slug or (q.cache and q.cache.title_slug)
        end
    end

    for _, q in ipairs(questions) do
        if q.bufnr and tab_bufs[q.bufnr] then
            return q.q and q.q.title_slug or (q.cache and q.cache.title_slug)
        end
    end

    return nil
end

---@param slugs string[]
---@return integer
function M.resolve_current_index(slugs)
    local cur_slug = current_open_slug()
    if cur_slug then
        for i, s in ipairs(slugs) do
            if s == cur_slug then
                return i
            end
        end
    end
    return (M.active and M.active.last_index) or 0
end

---@param step integer 1 for next, -1 for prev
---@param opts? { todo_only?: boolean }
function M.jump(step, opts)
    opts = opts or {}
    local active = M.get_active()
    if not active then
        return log.warn("还没有选定题库，请先通过 :Leet topics / :Leet companies / :Leet top_interview 打开一个题库")
    end

    local questions = problemlist.get_by_title_slugs(active.slugs)
    if vim.tbl_isempty(questions) then
        return log.warn("当前题库缓存为空，请先运行 :Leet cache update")
    end

    local slugs = {}
    for _, q in ipairs(questions) do
        table.insert(slugs, q.title_slug)
    end

    local cur_idx = M.resolve_current_index(slugs)
    local idx = cur_idx + step
    if cur_idx == 0 and step < 0 then
        idx = #questions
    end

    local target = nil
    local target_idx = nil
    while idx >= 1 and idx <= #questions do
        local cand = questions[idx]
        local paid_blocked = cand.paid_only and not config.auth.is_premium
        local todo_ok = (not opts.todo_only) or (cand.status ~= "ac")
        if not paid_blocked and todo_ok then
            target = cand
            target_idx = idx
            break
        end
        idx = idx + step
    end

    if not target then
        if step > 0 then
            if opts.todo_only then
                return log.info(("🎉 题库「%s」后面已经没有未做题目了！"):format(active.name))
            end
            return log.info(("🎉 已到达题库「%s」最后一题！"):format(active.name))
        else
            return log.info(("已在题库「%s」第一题。"):format(active.name))
        end
    end

    active.last_index = target_idx
    log.info(("%s [%d/%d] → %s. %s"):format(
        active.name,
        target_idx,
        #questions,
        tostring(target.frontend_id),
        target.title
    ))

    local question_picker = require("leetcode.picker.question")
    question_picker.select(target)
end

function M.next()
    M.jump(1, { todo_only = false })
end

function M.next_todo()
    M.jump(1, { todo_only = true })
end

function M.prev()
    M.jump(-1, { todo_only = false })
end

function M.open_active()
    local active = M.get_active()
    if not active then
        return log.warn("还没有选定题库，请先运行 :Leet topics / :Leet companies / :Leet top_interview")
    end
    local questions = problemlist.get_by_title_slugs(active.slugs)
    if vim.tbl_isempty(questions) then
        return log.warn("当前题库缓存为空，请先运行 :Leet cache update")
    end
    require("leetcode.picker").question(questions)
end

---@param kind "topics" | "companies"
---@return lc.QuestionBank[]
function M.get_banks(kind)
    local user_banks = config.user.banks
    if type(user_banks) == "table" and type(user_banks[kind]) == "table" then
        return user_banks[kind]
    end
    return default_banks[kind] or {}
end

---@param slugs string[]
---@param by_slug table<string, lc.cache.Question>
---@return lc.cache.Question[], integer
local function resolve_bank(slugs, by_slug)
    local matched = {}
    local ac_count = 0

    for _, slug in ipairs(slugs or {}) do
        local q = by_slug[slug]
        if q then
            table.insert(matched, q)
            if q.status == "ac" then
                ac_count = ac_count + 1
            end
        end
    end

    return matched, ac_count
end

---@param kind "topics" | "companies"
---@param title string
function M.pick(kind, title)
    local list = M.get_banks(kind)
    if vim.tbl_isempty(list) then
        return log.warn("No question banks configured for: " .. kind)
    end

    local problems = problemlist.get() or {}
    if vim.tbl_isempty(problems) then
        return log.warn("Problem cache is empty; try running :Leet cache update")
    end

    local by_slug = {}
    for _, q in ipairs(problems) do
        if q.title_slug then
            by_slug[q.title_slug] = q
        end
    end

    local entries = {}
    for _, bank in ipairs(list) do
        local questions, ac_count = resolve_bank(bank.slugs, by_slug)
        local total = #questions
        local progress = ("[%d/%d]"):format(ac_count, total)
        table.insert(entries, {
            text = ("%s %s %s"):format(bank.name, progress, bank.desc or ""),
            bank = bank,
            questions = questions,
            ac_count = ac_count,
            total = total,
            progress = progress,
        })
    end

    local lc_picker = require("leetcode.picker")
    local function open_entry(entry)
        if not entry or vim.tbl_isempty(entry.questions) then
            return log.warn("No matching questions found for this bank")
        end
        M.set_active(entry.bank.name, entry.questions)
        lc_picker.question(entry.questions)
    end

    local ok_snacks, snacks_picker = pcall(require, "snacks.picker")
    if ok_snacks and snacks_picker then
        local completed = false
        snacks_picker.pick({
            items = entries,
            title = title,
            format = function(item)
                local hl = (item.total > 0 and item.ac_count == item.total) and "DiagnosticOk"
                    or "DiagnosticInfo"
                return {
                    { item.progress .. " ", hl },
                    { item.bank.name, "Normal" },
                    { "  " .. (item.bank.desc or ""), "Comment" },
                }
            end,
            layout = {
                preset = "select",
                preview = false,
                layout = {
                    width = 0.72,
                    height = 0.55,
                },
            },
            actions = {
                confirm = function(p, item)
                    if completed or not item then
                        return
                    end
                    completed = true
                    p:close()
                    vim.schedule(function()
                        open_entry(item)
                    end)
                end,
            },
            on_close = function()
                completed = true
            end,
        })
    else
        vim.ui.select(entries, {
            prompt = title,
            format_item = function(item)
                return ("%s %s  %s"):format(item.progress, item.bank.name, item.bank.desc or "")
            end,
        }, function(choice)
            if choice then
                open_entry(choice)
            end
        end)
    end
end

function M.topics()
    M.pick("topics", "Topics (专题题库)")
end

function M.companies()
    M.pick("companies", "Companies (公司高频题库)")
end

return M
