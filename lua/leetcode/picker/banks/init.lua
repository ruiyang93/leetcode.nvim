local log = require("leetcode.logger")
local config = require("leetcode.config")
local default_banks = require("leetcode.config.banks")
local problemlist = require("leetcode.cache.problemlist")

local M = {}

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
