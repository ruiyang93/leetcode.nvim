local source = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(source, ":p:h:h")
local lazy_root = vim.fn.fnamemodify(root, ":h")

package.path = table.concat({
    root .. "/lua/?.lua",
    root .. "/lua/?/init.lua",
    lazy_root .. "/nui.nvim/lua/?.lua",
    lazy_root .. "/nui.nvim/lua/?/init.lua",
    lazy_root .. "/plenary.nvim/lua/?.lua",
    lazy_root .. "/plenary.nvim/lua/?/init.lua",
    package.path,
}, ";")

local image_links = require("leetcode.parser.image_links")
local Normalizer = require("leetcode.parser.normalizer")
local config = require("leetcode.config")

local function assert_equal(actual, expected, label)
    if actual ~= expected then
        local message = "%s\nexpected: %s\nactual:   %s"
        error(message:format(label, vim.inspect(expected), vim.inspect(actual)))
    end
end

local function assert_list(actual, expected, label)
    assert_equal(vim.inspect(actual), vim.inspect(expected), label)
end

local url = "https://assets.leetcode.com/uploads/2023/07/02/example1.png"

assert_equal(
    image_links.markdown_images_to_html("![Example 1](" .. url .. ")"),
    '<img alt="Example 1" src="' .. url .. '" />',
    "markdown image syntax should normalize to an html img tag"
)

assert_equal(
    Normalizer:norm("![Example 1](" .. url .. ")"),
    '&lcnl;&lcnl;<img alt="Example 1" src="' .. url .. '" />&lcnl;&lcnl;',
    "normalizer should pass markdown image syntax through as an html img tag"
)

assert_list(
    image_links.extract("![Example 1](" .. url .. ")"),
    { url },
    "raw markdown image links should be detected"
)

assert_list(
    image_links.extract("[img](" .. url .. ")"),
    { url },
    "rendered image links should be detected"
)

assert_list(
    image_links.extract("[LeetCode](https://leetcode.com/problems/two-sum/)"),
    {},
    "non-image markdown links should not be rendered as images"
)

config.user.image_support = true

local downloads = {}
local renders = {}
local clears = 0

package.preload["image"] = function()
    return {
        from_url = function(link, opts, cb)
            table.insert(downloads, { link = link, opts = opts })
            cb({
                render = function(_, render_opts)
                    table.insert(renders, render_opts)
                end,
                clear = function()
                    clears = clears + 1
                end,
            })
        end,
    }
end

local Description = require("leetcode-ui.split.description")
local bufnr = vim.api.nvim_create_buf(false, true)
local winid = vim.api.nvim_get_current_win()

vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "![Example 1](" .. url .. ")" })

local description = {
    bufnr = bufnr,
    winid = winid,
    images = {},
}

Description.draw_imgs(description)

assert_equal(downloads[1].link, url, "description renderer should load markdown image urls")
assert_equal(downloads[1].opts.buffer, bufnr, "image backend should receive the description buffer")
assert_equal(downloads[1].opts.window, winid, "image backend should receive the description window")
assert_equal(renders[1].y, 1, "first markdown image should render on the first buffer line")

Description.draw_imgs(description)

assert_equal(clears, 1, "cached image should be cleared before redraw")
assert_equal(renders[2].y, 1, "cached image should render again on redraw")
