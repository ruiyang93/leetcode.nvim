local M = {}

local function escape_attr(value)
    return (value or ""):gsub("\"", "&quot;"):gsub("<", "&lt;"):gsub(">", "&gt;")
end

local function normalize_url(url)
    return (url or ""):gsub("&amp;", "&")
end

---@param url string
---@return boolean
function M.is_image_url(url)
    local path = normalize_url(url):lower():gsub("[?#].*$", "")
    return path:match("%.png$") ~= nil
        or path:match("%.jpe?g$") ~= nil
        or path:match("%.gif$") ~= nil
        or path:match("%.webp$") ~= nil
        or path:match("%.bmp$") ~= nil
        or path:match("%.svg$") ~= nil
end

---@param text string
---@return string
function M.markdown_images_to_html(text)
    return (text or ""):gsub("!%[([^%]]*)%]%((https?://[^%s%)]+)%)", function(alt, src)
        return ('<img alt="%s" src="%s" />'):format(escape_attr(alt), escape_attr(src))
    end)
end

---@param line string
---@return string[]
function M.extract(line)
    local urls = {}
    local seen = {}

    local function add(url, require_image_ext)
        url = normalize_url(url)
        if seen[url] or (require_image_ext and not M.is_image_url(url)) then
            return
        end

        seen[url] = true
        table.insert(urls, url)
    end

    for url in (line or ""):gmatch("!%[[^%]]*%]%((https?://[^%s%)]+)%)") do
        add(url, false)
    end

    for url in (line or ""):gmatch("%[[^%]]*%]%((https?://[^%s%)]+)%)") do
        add(url, true)
    end

    return urls
end

return M
